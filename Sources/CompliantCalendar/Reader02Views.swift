import SwiftUI
import AppKit
import WebKit
import UniformTypeIdentifiers
import CalendarCore
import MailCore

// READER02 UI: multi-select .eml export, Export as PDF, the .eml viewer window, Forward as Attachment (reader + row
// drag onto the composer), read receipts (composer toggle, reader bar, setting). Decisions: MailCore/Reader02.swift.
// Hooks (one line each, none in hot files): MailOrganiseViews (BulkBar export button), ReaderActions2 (⋯ items),
// ReaderActions3 (receipt bar), ComposeInline (toggle), MailSettingsView (setting), AppLifecycle (.eml open),
// MailRichEditor (row drop), MailReaderExtras (close viewers on lock / wipe / sign-out).

/// Writes a file and flags it quarantined (callable off the main thread).
enum Reader02Files {
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .withoutOverwriting])
        let v = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));niivo;"
        _ = v.withCString { p in setxattr(url.path, "com.apple.quarantine", p, strlen(p), 0, 0) }
    }

    static func names(in folder: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
    }
}

// MARK: - 1. Export (.eml, multi-select) + Export as PDF

@MainActor
enum Reader02Export {
    /// The bulk bar's "Export…": one folder, one gate decision per message (`ReaderGates.saveEML`), refused ones are
    /// skipped and counted. A conversation row exports the row's own message (the newest in this folder), not every
    /// member. Fetch + write run off the main thread; names never overwrite.
    static func exportSelected(app: AppModel) {
        let mail = app.mail
        let ids = Set(MailChrome.shared.targets(mail))
        guard !ids.isEmpty, let svc = mail.sync?.readerService else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = L("Export"); panel.message = L("Choose a folder for the %lld messages (.eml)", ids.count)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        // Policies are evaluated after the panel closes (a lock or label sync may have happened meanwhile).
        guard !app.trust.hidesContent else { return }
        let items = mail.visibleRows.filter { ids.contains($0.id) }.map {
            EMLExport.Item(id: $0.id, mailbox: $0.mailbox, subject: $0.message.subject,
                           policy: mail.policy(for: $0.message, mailbox: $0.mailbox))
        }
        let copyOut = app.trust.effectivePolicy(forAccount: app.focusedAccountId).allowCopyOut
        Task.detached(priority: .userInitiated) {
            let plan = EMLExport.plan(items, deviceCopyOut: copyOut, existing: Reader02Files.names(in: folder))
            var saved = 0, failed = 0
            for (item, name) in plan.accepted {
                do {
                    let data = try await svc.mimeSource(messageId: item.id, mailbox: item.mailbox)
                    try Reader02Files.write(data, to: folder.appending(path: name))
                    saved += 1
                } catch { failed += 1 }
            }
            let text = EMLExport.summary(saved: saved, refused: plan.refused, failed: failed)
            let s = saved
            await MainActor.run {
                app.mail.toast(MailToast(text: text, symbol: s > 0 ? "square.and.arrow.down" : "lock.fill", isError: s == 0))
            }
        }
    }

    /// Export as PDF: the print document (header block, label markings, watermark) rendered offscreen and printed to
    /// a file. Gate: `ReaderGates.exportPDF` (PRINT + device print + device copy-out).
    static func exportPDF(_ r: ReaderState, app: AppModel) {
        let p = r.policy, t = app.trust.effectivePolicy(forAccount: r.accountId)
        if let why = ReaderGates.exportPDF(p, devicePrint: t.allowPrint, deviceCopyOut: t.allowCopyOut) {
            app.mail.toast(MailToast(text: why, symbol: "doc.richtext", isError: true)); NSSound.beep(); return
        }
        guard let rendered = app.mail.rendered(r) else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = EMLExport.fileName(subject: r.header.subject, ext: "pdf")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let m = r.header
        let html = PrintDocument.html(
            bodyHTML: InlineImageStore.shared.html(for: r, base: rendered.html), subject: m.subject,
            from: m.from.map { $0.name.isEmpty ? $0.address : "\($0.name) <\($0.address)>" } ?? "",
            to: (m.toRecipients + m.ccRecipients).map(\.display).joined(separator: ", "),
            date: A11yPrefs.shared.regional.dateTime(m.received),
            headerMarking: p.headerMarking, footerMarking: p.footerMarking, watermark: p.watermark)
        ReaderPDF.start(html: html, to: url, app: app)
    }
}

/// Offscreen WKWebView (JS off, remote loads blocked, nothing navigates) printed with a save disposition.
@MainActor
final class ReaderPDF: NSObject, WKNavigationDelegate {
    private static var active: ReaderPDF?
    private let web: WKWebView
    private let url: URL
    private weak var app: AppModel?

    static func start(html: String, to url: URL, app: AppModel) { active = ReaderPDF(html: html, url: url, app: app) }

    private init(html: String, url: URL, app: AppModel) {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 1000), configuration: cfg)
        self.url = url; self.app = app
        super.init()
        web.navigationDelegate = self
        let w = web
        RemoteBlocker.get { list in
            guard let list else { NSSound.beep(); ReaderPDF.active = nil; return }   // never render with remote loads open
            w.configuration.userContentController.add(list)
            w.loadHTMLString(html, baseURL: nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let s = action.request.url?.scheme
        return (s == nil || s == "about") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit; info.verticalPagination = .automatic
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let op = web.printOperation(with: info)
        op.showsPrintPanel = false; op.showsProgressPanel = false
        op.view?.frame = web.bounds
        // Asynchronous (WKWebView renders print pages asynchronously); the callback reports the result.
        if let w = NSApp.keyWindow ?? NSApp.mainWindow {
            op.runModal(for: w, delegate: self, didRun: #selector(printed(_:success:contextInfo:)), contextInfo: nil)
        } else {
            finish(op.run())
        }
    }

    @objc private func printed(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) { finish(success) }

    private func finish(_ ok: Bool) {
        let done = ok && FileManager.default.fileExists(atPath: url.path)
        app?.mail.toast(done ? MailToast(text: L("Saved %@", url.lastPathComponent), symbol: "doc.richtext")
                        : MailToast(text: L("The PDF couldn't be saved"), symbol: "exclamationmark.triangle", isError: true))
        Self.active = nil
    }
}

// MARK: - 3. Forward as attachment

@MainActor
enum Reader02Forward {
    /// Reader ⋯ → Forward as Attachment: a new message with this one attached as an Outlook item.
    static func start(_ r: ReaderState, app: AppModel) {
        if let why = ForwardAsAttachment.refusal(r.header, policy: r.policy) {
            app.mail.toast(MailToast(text: why, symbol: "lock.fill", isError: true)); NSSound.beep(); return
        }
        let mail = app.mail
        mail.compose()
        guard let c = mail.composer else { return }
        let s = r.header.subject
        if !s.isEmpty { c.subject = "FW: " + s }
        attach(ids: [r.header.id], to: c, app: app)
    }

    /// Gate each message (its own policy, fail closed), load its body if not cached (off main), add item chips.
    static func attach(ids: [String], to c: ComposerState, app: AppModel) {
        let mail = app.mail
        if let why = mail.attachGateReason(c) { c.editor.notice = why; return }
        guard let store = mail.store, let sync = mail.sync else { c.editor.notice = L("The message couldn't be attached."); return }
        let service = sync.messageService
        c.editor.notice = L("Attaching…")
        Task { @MainActor [weak c] in
            var refused: [String] = [], added = 0
            for id in ids {
                let loaded: (MailMessage, String)? = await Task.detached {
                    guard let m = try? store.message(id: id, includeBody: true) else { return nil }
                    return (m, store.mailbox(forFolder: m.folderId))
                }.value
                guard let c else { return }
                guard let loaded else { refused.append(L("A message isn't on this Mac.")); continue }
                var m = loaded.0
                let mb = loaded.1
                let policy = mail.policy(for: m, mailbox: mb)
                if let why = ForwardAsAttachment.refusal(m, policy: policy) { refused.append(why); continue }
                if m.body == nil {
                    guard let full = try? await service.message(id: id, mailbox: mb) else { refused.append(L("“%@” couldn't be loaded", m.subject)); continue }
                    // The fetched copy may know a label the cached header didn't: gate again.
                    if let why = ForwardAsAttachment.refusal(full, policy: mail.policy(for: full, mailbox: mb)) { refused.append(why); continue }
                    m = full
                }
                c.editor.add(ForwardAsAttachment.outgoing(m, mailbox: mb))
                added += 1
            }
            guard let c else { return }
            c.editor.notice = refused.isEmpty ? nil : L("Not attached: %@", Array(Set(refused)).joined(separator: " "))
            if added == 0, refused.isEmpty { c.editor.notice = nil }
        }
    }

    /// Row drag (newline-separated ids) dropped on a composer's editor. Only ids of rows currently in the list count,
    /// so ordinary text drops are untouched (memory-only check, no store work on the main thread).
    static func handleDrop(_ text: String, editor: ComposerEditorState) -> Bool {
        guard let app = AppLifecycle.shared.model else { return false }
        let ids = ForwardAsAttachment.dragIds(text)
        let visible = Set(app.mail.visibleRows.map(\.id))
        guard !ids.isEmpty, ids.allSatisfy(visible.contains),
              let c = app.mail.openComposers.first(where: { $0.editor === editor }) else { return false }
        attach(ids: ids, to: c, app: app)
        return true
    }
}

// MARK: - 4. Read receipts

@MainActor @Observable
final class ReadReceiptModel {
    static let shared = ReadReceiptModel()

    var mode: ReadReceiptMode = ReadReceiptMode(rawValue: UserDefaults.standard.string(forKey: ReadReceiptMode.defaultsKey) ?? "") ?? .ask {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: ReadReceiptMode.defaultsKey) }
    }
    /// Composer toggle per composer (mirrors `DraftSession.requestReadReceipt`, which is what's sent).
    var requested: [UUID: Bool] = [:]
    private(set) var ledger = ReadReceiptLedger()
    private(set) var ledgerLoaded = false
    @ObservationIgnored private var loading = false
    @ObservationIgnored private weak var loadedStore: MailStore?
    var sending: Set<String> = []
    /// Messages whose receipt was refused by label policy this session (toast once, stay unhandled).
    @ObservationIgnored private var blockedShown: Set<String> = []

    /// Reopened draft: restore the toggle from the server, unless the user already changed it.
    func adoptServer(_ c: ComposerState, on: Bool) {
        guard requested[c.id] == nil else { return }
        c.session.adoptServerReadReceipt(on)
        requested[c.id] = on
    }

    func toggle(_ c: ComposerState, _ on: Bool) {
        requested[c.id] = on
        c.session.requestReadReceipt = on
        c.onEdit?()   // autosave picks it up (the draft value changes in DraftSession.applied)
    }

    func isOn(_ c: ComposerState) -> Bool { requested[c.id] ?? c.session.requestReadReceipt }

    func loadLedger(_ store: MailStore) {
        if loadedStore !== store { ledgerLoaded = false; ledger = ReadReceiptLedger(); loadedStore = store }
        guard !ledgerLoaded, !loading else { return }
        loading = true
        Task { @MainActor in
            let l = await Task.detached { store.sealed(ReadReceiptLedger.self, for: ReadReceiptLedger.key) }.value
            if loadedStore === store { ledger = l ?? ReadReceiptLedger(); ledgerLoaded = true }
            loading = false
        }
    }

    func markHandled(_ id: String, store: MailStore) {
        ledger.add(id)
        let snapshot = ledger
        Task.detached(priority: .utility) { try? store.setSealed(snapshot, for: ReadReceiptLedger.key) }
    }

    func action(_ r: ReaderState, mail: MailModel) -> ReadReceiptAction {
        guard ledgerLoaded else { return .none }
        let requested = ReaderTools.shared.readReceiptRequested(r.header.id)
        let wk = mail.folders.values.lazy.flatMap { $0 }.first { $0.id == r.header.folderId }?.wellKnown
        let inSent = wk == .sentitems || wk == .drafts || wk == .outbox
        return ReadReceipts.decide(requested: requested, mode: mode, message: r.header, mailbox: r.mailbox, policy: r.policy,
                                   ownAddresses: MailListUI.shared.meSet(mail), inSentOrDrafts: inSent,
                                   handled: ledger.contains(r.header.id) || sending.contains(r.header.id))
    }

    func send(_ r: ReaderState, app: AppModel) {
        let mail = app.mail
        guard let store = mail.store, let sync = mail.sync, !sending.contains(r.header.id) else { return }
        let id = r.header.id
        // Mandatory labelling: the policy default goes on the receipt through the normal label stamp (MailDraft
        // labelId + msip_labels header, as on any send); no appliable default → not sent, the message stays unhandled.
        let purview = PurviewPolicy.shared
        let decision = ReadReceipts.label(settings: purview.settings, tree: mail.compliance.labelTree())
        if case .blocked(let why) = decision {
            if !blockedShown.contains(id) {
                blockedShown.insert(id)
                mail.toast(MailToast(text: why, symbol: "tag", isError: true))
            }
            return
        }
        let settings = purview.settings
        guard let d = ReadReceipts.labelled(ReadReceipts.draft(for: r.header, policy: r.policy, readAt: Date(), me: mail.me?.address),
                                            decision: decision,
                                            header: { PurviewPolicy.stampDisabled ? nil : PurviewPolicy.header(labelId: $0, privileged: false, setAt: Date(), settings: settings, tenant: purview.accountTenant) })
        else { return }
        sending.insert(id)
        markHandled(id, store: store)   // once per message, even if sending fails (no retry loop on every open)
        Task { @MainActor in
            do {
                _ = try await sync.queueSend(d, undoSeconds: 0)
                mail.toast(MailToast(text: L("Read receipt sent"), symbol: "checkmark.message"))
            } catch {
                mail.toast(MailToast(text: L("The read receipt couldn't be sent"), symbol: "exclamationmark.triangle", isError: true))
            }
            sending.remove(id)
        }
    }

    func ignore(_ r: ReaderState, mail: MailModel) {
        guard let store = mail.store else { return }
        markHandled(r.header.id, store: store)
    }

    func clear() { blockedShown = []; requested = [:]; ledger = ReadReceiptLedger(); ledgerLoaded = false; loadedStore = nil; sending = [] }
}

/// Reader bar: "<sender> asked for a read receipt  [Send Receipt] [Ignore]". "Always send" sends without the bar
/// (never for labelled / private / protected mail, which always asks).
struct ReadReceiptBar: View {
    @Environment(AppModel.self) private var app
    var reader: ReaderState
    var body: some View {
        let model = ReadReceiptModel.shared
        let action = model.action(reader, mail: app.mail)
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)   // always a child, so .task / .onChange run when no bar shows
            if action == .ask {
                HStack(spacing: 8) {
                    NSymbol("checkmark.message", size: 12)
                    Text(reader.policy.redactDetails ? L("The sender asked for a read receipt")
                         : L("%@ asked for a read receipt", reader.header.from?.name.isEmpty == false ? reader.header.from!.name : (reader.header.from?.address ?? L("The sender"))))
                        .font(.callout).lineLimit(1)
                    Spacer()
                    Button(L("Send Receipt")) { model.send(reader, app: app) }
                    Button(L("Ignore")) { model.ignore(reader, mail: app.mail) }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.08))
                .accessibilityElement(children: .contain)
            }
        }
        .task(id: reader.header.id) { if let s = app.mail.store { model.loadLedger(s) } }
        .onChange(of: action) { _, a in if a == .send { model.send(reader, app: app) } }
        .onAppear { if action == .send { model.send(reader, app: app) } }
    }
}

struct ReadReceiptSettingRow: View {
    @Bindable var model = ReadReceiptModel.shared
    var body: some View {
        Picker(L("Read receipts requested by senders"), selection: $model.mode) {
            ForEach(ReadReceiptMode.allCases) { Text(L($0.title)).tag($0) }
        }
        .help(L("Labelled, private or encrypted mail always asks, whatever this says. Exchange may also send receipts on its own when a message is marked read."))
    }
}

// MARK: - 2. .eml viewer (read-only window)

@MainActor
enum EMLViewer {
    private static var windows: [NSWindow] = []
    private static let delegate = Closer()

    /// Reads + parses off the main thread, then opens a read-only window. Nothing is saved or cached.
    static func open(_ url: URL, app: AppModel) {
        guard url.isFileURL, !app.trust.hidesContent else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        let labelScope = LabelScope(app.auth?.tenantId)   // the signed-in account's tenant (MULTI-ACCOUNT-PLAN step 1)
        Task { @MainActor in
            let result: Result<EMLDocument, Error> = await Task.detached(priority: .userInitiated) {
                Result { try EMLReader.read(url: url, scope: labelScope) }
            }.value
            if scoped { url.stopAccessingSecurityScopedResource() }
            guard !app.trust.hidesContent else { return }
            switch result {
            case .failure(let e):
                app.mail.toast(MailToast(text: "\(url.lastPathComponent): \(EMLReader.describe(e))", symbol: "envelope.badge", isError: true))
            case .success(let doc):
                let policy = EMLReader.policy(doc, engine: app.mail.started ? app.mail.compliance : nil)
                show(doc, policy: policy, fileName: url.lastPathComponent, app: app)
            }
        }
    }

    private static func show(_ doc: EMLDocument, policy: ContentPolicy, fileName: String, app: AppModel) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = EMLReader.mayShowBody(policy) && !doc.subject.isEmpty ? doc.subject : fileName
        w.isReleasedWhenClosed = false
        w.sharingType = .none   // opened files: always excluded from screen capture / sharing
        w.contentView = NSHostingView(rootView: EMLViewerView(doc: doc, policy: policy, fileName: fileName).environment(app))
        w.delegate = delegate
        w.center()
        windows.append(w)
        w.makeKeyAndOrderFront(nil)
    }

    /// Files dropped on the Mail window: only local .eml files are taken (at most 10).
    static func drop(_ urls: [URL], app: AppModel) -> Bool {
        let eml = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "eml" }.prefix(10)
        guard !eml.isEmpty else { return false }
        for u in eml { open(u, app: app) }
        return true
    }

    /// Lock / wipe / sign-out.
    static func closeAll() {
        let ws = windows; windows = []
        for w in ws { w.delegate = nil; w.contentView = nil; w.close() }
    }

    final class Closer: NSObject, NSWindowDelegate {
        func windowWillClose(_ n: Notification) {
            guard let w = n.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                EMLViewer.windows.removeAll { $0 === w }
                w.contentView = nil
            }
        }
    }
}

struct EMLViewerView: View {
    @Environment(AppModel.self) private var app
    var doc: EMLDocument
    var policy: ContentPolicy
    var fileName: String

    var body: some View {
        if app.trust.hidesContent {
            Text(L("Locked")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let showBody = EMLReader.mayShowBody(policy)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(showBody ? (doc.subject.isEmpty ? L("(no subject)") : doc.subject) : fileName).font(.title3.weight(.semibold)).lineLimit(2)
                        Spacer()
                        Text(L("Opened file · read-only")).font(.caption).foregroundStyle(.secondary)
                    }
                    if showBody {
                        row(L("From"), doc.from); row(L("To"), doc.to); row(L("Cc"), doc.cc); row(L("Date"), doc.date)
                    }
                    if let m = policy.headerMarking, showBody { Text(m).font(.caption.weight(.semibold)).foregroundStyle(.orange) }
                }
                .padding(12)
                Divider()
                if !showBody {
                    Text(reason).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    EMLWebView(html: html, allowSelection: policy.allowCopy && app.trust.effectivePolicy(forAccount: app.focusedAccountId).allowCopyOut)
                    if !doc.attachments.isEmpty { attachments }
                }
            }
            .modifier(SelectableIf(on: policy.allowCopy && app.trust.effectivePolicy(forAccount: app.focusedAccountId).allowCopyOut))
            .frame(minWidth: 520, minHeight: 360)
        }
    }

    private var reason: String {
        if doc.isEncrypted { return L("This message is encrypted. Open it in Outlook.") }
        if case .unknown = policy.labelState { return L("This message's sensitivity label isn't in your synced policy (or belongs to another organisation), so it isn't shown.") }
        return L("This message can't be shown.")
    }

    private var html: String {
        let raw = doc.html ?? EMLReader.htmlFromText(doc.text ?? "")
        let clean = HTMLSanitizer.sanitize(raw, allowRemote: false).html
        return InlineImages.rewrite(clean, parts: doc.inlineParts).html
    }

    @ViewBuilder private func row(_ k: String, _ v: String) -> some View {
        if !v.isEmpty { (Text(k + ": ").bold() + Text(v)).font(.callout).lineLimit(2) }
    }

    private var attachments: some View {
        let why = AttachmentRights.check(.save, policy: policy, device: AttachmentController.device(app))
        return VStack(alignment: .leading, spacing: 4) {
            Divider()
            ForEach(doc.attachments) { a in
                HStack {
                    NSymbol(a.isNestedMessage ? "envelope" : "paperclip", size: 11)
                    Text(a.name).lineLimit(1)
                    if !a.isNestedMessage { Text(A11yPrefs.shared.regional.byteCount(a.size)).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button(L("Save…")) { save(a) }
                        .disabled(why != nil || a.isNestedMessage || a.data.isEmpty)
                        .help(a.isNestedMessage ? L("Nested messages can't be saved from here") : (why ?? L("Save a copy")))
                }
                .font(.callout)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func save(_ a: EMLAttachment) {
        // Re-checked at click time (trust may have changed since the window opened).
        if let why = AttachmentRights.check(.save, policy: policy, device: AttachmentController.device(app)) {
            app.mail.toast(MailToast(text: why, symbol: "lock.fill", isError: true)); return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = AttachmentFiles.safeName(a.name)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let data = a.data, mail = app.mail
        Task.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }   // the panel confirmed replacing
            let ok = (try? Reader02Files.write(data, to: url)) != nil
            await MainActor.run {
                mail.toast(ok ? MailToast(text: L("Saved %@", url.lastPathComponent), symbol: "square.and.arrow.down")
                           : MailToast(text: L("Couldn't save %@", url.lastPathComponent), symbol: "exclamationmark.triangle", isError: true))
            }
        }
    }
}

/// The opened message's body: sanitised HTML, JavaScript off, remote loads blocked (nothing renders without the
/// block list), no navigation at all.
struct EMLWebView: NSViewRepresentable {
    var html: String
    var allowSelection: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.navigationDelegate = context.coordinator
        w.allowsLinkPreview = false
        load(w)
        return w
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    private func load(_ w: WKWebView) {
        let noSelect = allowSelection ? "" : "<style>*{-webkit-user-select:none!important;user-select:none!important}</style>"
        let page = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'\">" + noSelect + html
        RemoteBlocker.get { list in
            guard let list else { return }   // fail closed: no block list → nothing rendered
            w.configuration.userContentController.add(list)
            w.loadHTMLString(page, baseURL: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let s = action.request.url?.scheme
            return (action.navigationType == .other && (s == nil || s == "about")) ? .allow : .cancel
        }
    }
}
