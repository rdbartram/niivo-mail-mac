import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AppIntents
import CalendarCore
import MailCore

// EXTRAS02: app wiring for the 0.2 extras. Pure rules: MailCore/Extras02.swift (CoreSelfTest Extras02Tests).
// Built and stub-tested through MailCore only: not clicked through in the app. Hooks are tagged EXTRAS02.

// MARK: - 1. Services menu

/// NSServices provider (`NSApp.servicesProvider`, set in LifecycleDelegate). Needs the NSServices Info.plist entries
/// (see the 0.2 extras report). Nothing is composed or saved behind the app lock: requests wait like mailto: links.
@MainActor
final class NiivoServices: NSObject {
    static let shared = NiivoServices()

    private enum Pending { case text(String), files([URL]), event(String) }
    private var queue: [Pending] = []
    private var drainTask: Task<Void, Never>?

    /// "Mail Selection with niivo": text → a new message with that body; files → a new message with them attached.
    @objc func mailSelection(_ pb: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            enqueue(.files(Array(urls.prefix(20))))
        } else if let s = pb.string(forType: .string), !s.isEmpty {
            enqueue(.text(String(s.prefix(MailtoLink.maxBody))))
        } else {
            error.pointee = L("Nothing to mail in the selection.") as NSString
        }
    }

    /// "Add to niivo Calendar": selected text with a date → the event editor, prefilled (nothing saved until Save).
    @objc func addToCalendar(_ pb: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let s = pb.string(forType: .string), !s.isEmpty else { error.pointee = L("Select some text with a date.") as NSString; return }
        guard ServiceEventText.proposal(s, now: Date()) != nil else {
            error.pointee = L("niivo couldn't find a date in the selection.") as NSString
            NSSound.beep()
            return
        }
        enqueue(.event(String(s.prefix(ServiceEventText.maxInput))))
    }

    private func enqueue(_ p: Pending) {
        queue.append(p)
        AppLifecycle.shared.ensureMainWindow()
        guard drainTask == nil else { return }
        drainTask = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(600)
            while let self, !self.queue.isEmpty, Date() < deadline {
                if let model = AppLifecycle.shared.model, !model.trust.hidesContent {
                    await self.handle(model)
                }
                if !self.queue.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
            }
            self?.queue = []; self?.drainTask = nil
        }
    }

    private func handle(_ model: AppModel) async {
        guard let next = queue.first else { return }
        switch next {
        case .text(let body):
            guard model.mail.started else { return }
            queue.removeFirst()
            if model.section != .mail { model.section = .mail }
            model.mail.compose()
            model.mail.composer?.editor.insert(RichDoc.plain(body + "\n"), at: NSRange(location: 0, length: 0))
        case .files(let urls):
            guard model.mail.started else { return }
            queue.removeFirst()
            // File reads off the main thread; size / name rules before any byte is read.
            let read: [(OutgoingAttachment?, String?)] = await Task.detached {
                urls.map { u -> (OutgoingAttachment?, String?) in
                    let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if let why = AttachmentUpload.invalidReason(size: size, name: u.lastPathComponent) { return (nil, why) }
                    guard let data = try? Data(contentsOf: u, options: .mappedIfSafe) else { return (nil, L("Couldn't read %@.", u.lastPathComponent)) }
                    let mime = UTType(filenameExtension: u.pathExtension)?.preferredMIMEType ?? AttachmentUpload.mimeType(forExtension: u.pathExtension)
                    return (OutgoingAttachment(name: u.lastPathComponent, contentType: mime, data: data), nil)
                }
            }.value
            guard !model.trust.hidesContent else { return }   // locked while reading: drop, compose nothing
            if model.section != .mail { model.section = .mail }
            model.mail.compose()
            guard let c = model.mail.composer else { return }
            if let why = c.editor.attachBlockReason { c.editor.notice = why; return }
            for (a, why) in read { if let a { c.editor.add(a) } else if let why { c.editor.notice = why } }
        case .event(let text):
            guard !model.writableCalendars.isEmpty, let p = ServiceEventText.proposal(text, now: Date()) else {
                if model.writableCalendars.isEmpty { return }
                queue.removeFirst(); return
            }
            queue.removeFirst()
            model.section = .calendar
            model.newEvent(start: p.start, end: p.end, allDay: p.isAllDay)
            guard model.showEditor else { return }
            model.editorDraft.subject = p.subject
        }
    }
}

// MARK: - 2. Recall (Graph beta, setting off by default)

@MainActor
enum Extras02Recall {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: MessageRecall.settingKey) }

    static func sentFolderId(_ mail: MailModel) -> String? {
        mail.folders["me"]?.first { $0.wellKnown == .sentitems }?.id
    }

    static func refusal(_ r: ReaderState, mail: MailModel) -> String? {
        if mail.bodyPrefetchSource as? GraphMailService == nil { return L("Recall needs a signed-in Microsoft 365 account") }
        return MessageRecall.refusal(r.header, mailbox: r.mailbox, sentFolderId: sentFolderId(mail), enabled: enabled)
    }

    static func recall(_ r: ReaderState, app: AppModel) {
        let mail = app.mail
        if let why = refusal(r, mail: mail) { mail.toast(MailToast(text: L(why), symbol: "arrow.uturn.backward", isError: true)); return }
        guard let svc = mail.bodyPrefetchSource as? GraphMailService else { return }
        let alert = NSAlert()
        alert.messageText = L("Recall this message? (beta)")
        alert.informativeText = L("Exchange tries to delete unread copies from recipients' mailboxes. It may not work for everyone (external, already read, other mail systems). You'll get a Message Recall Report mail with the result.")
        alert.addButton(withTitle: L("Request Recall")); alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let id = r.header.id
        Task { @MainActor in
            var err: Error?
            do { try await svc.recall(messageId: id) } catch { err = error }
            let o = MessageRecall.outcome(err)
            mail.toast(MailToast(text: L(MessageRecall.message(o)), symbol: o == .requested ? "arrow.uturn.backward" : "exclamationmark.triangle",
                                 isError: o != .requested))
        }
    }
}

/// ⋯ menu item in the reader (ReaderMoreItems). Only shown with the beta setting on.
struct Extras02RecallItem: View {
    @Environment(AppModel.self) private var app
    var reader: ReaderState
    var body: some View {
        if Extras02Recall.enabled, reader.mailbox == "me", reader.header.folderId == Extras02Recall.sentFolderId(app.mail) {
            Button(L("Recall Message… (beta)")) { Extras02Recall.recall(reader, app: app) }
                .disabled(Extras02Recall.refusal(reader, mail: app.mail) != nil)
        }
    }
}

// MARK: - 5. App Intents (compile in SwiftPM; Shortcuts needs the metadata step, see the report)

struct NewMailIntent: AppIntent {
    static let title: LocalizedStringResource = "New Mail"
    static let description = IntentDescription("Opens a new message in niivo mail.")
    static let openAppWhenRun = true

    @Parameter(title: "To") var to: String?
    @Parameter(title: "Subject") var subject: String?

    @MainActor
    func perform() async throws -> some IntentResult {
        var c = URLComponents(); c.scheme = "mailto"
        c.path = (to ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let s = subject, !s.isEmpty { c.queryItems = [URLQueryItem(name: "subject", value: String(s.prefix(MailtoLink.maxSubject)))] }
        AppLifecycle.shared.open(raw: c.string ?? "mailto:")   // the mailto: path: waits for unlock, never replaces a draft
        return .result()
    }
}

struct NextMeetingIntent: AppIntent {
    static let title: LocalizedStringResource = "Next Meeting"
    static let description = IntentDescription("The title and time of your next meeting, or Busy for private or labelled ones.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let s = await Self.answer()
        return .result(value: s, dialog: IntentDialog(stringLiteral: s))
    }

    @MainActor
    static func answer(now: Date = Date()) async -> String {
        guard let model = AppLifecycle.shared.model, !model.trust.hidesContent, let store = model.store else {
            return NextMeetingAnswer.busy
        }
        let ids = Set(model.calendars.filter { $0.access == .own }.map(\.id))
        guard !ids.isEmpty else { return NextMeetingAnswer.text(nil, policy: nil, locked: false, now: now) }
        let events = await Task.detached { (try? store.events(from: now, to: now.addingTimeInterval(7 * 86_400), calendarIds: ids)) ?? [] }.value
        let e = NextMeetingAnswer.pick(events, now: now)
        return NextMeetingAnswer.text(e, policy: e.map { model.policy(for: $0) }, locked: model.trust.hidesContent, now: now)
    }
}

struct NiivoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewMailIntent(), phrases: ["New mail in \(.applicationName)"], shortTitle: "New Mail", systemImageName: "square.and.pencil")
        AppShortcut(intent: NextMeetingIntent(), phrases: ["Next meeting in \(.applicationName)"], shortTitle: "Next Meeting", systemImageName: "calendar")
    }
}

// MARK: - 3 + 2 + 6. Settings (Mail tab)

struct Extras02SettingsSection: View {
    @Environment(AppModel.self) private var app
    @AppStorage(GhostTextGate.settingKey) private var ghost = false
    @AppStorage(MessageRecall.settingKey) private var recall = false
    private let transfer = SettingsTransfer.shared

    var body: some View {
        Section(L("Writing suggestions")) {
            Toggle(L("Suggest the next words while I write (on-device only, Tab accepts)"), isOn: $ghost)
                .disabled(!OnDeviceProvider.isAvailable)
            Text(OnDeviceProvider.isAvailable
                 ? L("Grey text after the cursor: Tab to accept, keep typing or Esc to ignore. Uses only Apple's on-device model, never a cloud AI, and never for private mail or labels that don't allow copying. Needs AI turned on in Settings › AI.")
                 : L("Needs Apple's on-device model, which isn't available on this Mac: %@.", OnDeviceProvider.status().title))
                .font(.caption).foregroundStyle(.secondary)
        }
        Section(L("Recall (beta)")) {
            Toggle(L("Show Recall Message for sent mail (Microsoft Graph beta)"), isOn: $recall)
            Text(L("Uses a Microsoft Graph beta API that may change or be unavailable for your tenant. A recall is only requested: Exchange sends a Message Recall Report with the result."))
                .font(.caption).foregroundStyle(.secondary)
        }
        Section(L("Move settings to another Mac")) {
            HStack {
                Button(L("Export Settings…")) { transfer.export(app) }
                Button(L("Import Settings…")) { transfer.importFile(app) }
            }
            Text(L("View, list toolbar (hover and swipe actions), notification and triage settings as a JSON file. No accounts, mailboxes, folders, signatures, AI keys or mail content."))
                .font(.caption).foregroundStyle(.secondary)
            if let s = transfer.status { Text(s).font(.caption).foregroundStyle(transfer.isError ? .red : .secondary) }
        }
    }
}

@MainActor @Observable
final class SettingsTransfer {
    static let shared = SettingsTransfer()
    var status: String?
    var isError = false

    func export(_ app: AppModel) {
        let e = SettingsExport.make(view: A11yPrefs.shared.prefs, notifications: app.mail.settings.notifications, ai: app.mail.ai.settings)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "niivo-mail-settings.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            let r: String? = await Task.detached {
                do { try e.encoded().write(to: url, options: .atomic); return nil } catch { return error.localizedDescription }
            }.value
            self.isError = r != nil
            self.status = r.map { L("Export failed: %@", $0) } ?? L("Settings exported.")
        }
    }

    func importFile(_ app: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            let r: Result<SettingsExport, Error> = await Task.detached {
                do {
                    let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard size <= SettingsExport.maxBytes else { throw SettingsExport.ImportError.tooLarge }
                    return .success(try SettingsExport.decode(try Data(contentsOf: url)))
                } catch { return .failure(error) }
            }.value
            switch r {
            case .failure(let e):
                self.isError = true
                self.status = (e as? SettingsExport.ImportError).map { L($0.description) } ?? L("Couldn't read the file.")
            case .success(let s):
                var v = A11yPrefs.shared.prefs; s.apply(view: &v); A11yPrefs.shared.prefs = v
                var ai = app.mail.ai.settings; s.apply(ai: &ai)
                if ai != app.mail.ai.settings { app.mail.ai.settings = ai }   // one write
                if s.notifications != nil {
                    let n = s.apply(notifications: app.mail.settings.notifications)
                    await app.mail.update { $0.notifications = n }
                }
                self.isError = false
                self.status = L("Settings imported.")
            }
        }
    }
}
