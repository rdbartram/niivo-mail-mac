import SwiftUI
import MailCore

// ORG02 views: sidebar group (Screener, Feed, Paper Trail, Search Folders), row menu, row marks + bundle header,
// reader note bar, sheets (search-folder editor, Run rules now, private note), View-menu commands, settings.

// MARK: - Sidebar

/// The ORG02 lists shown in the sidebar, in order.
@MainActor enum Org02Sidebar {
    static func views(_ o: Organise02) -> [Org02List] {
        (o.screenerOn ? [Org02List.screener(mailbox: "me")] : []) + [.feed(mailbox: "me"), .paperTrail(mailbox: "me")]
    }
    static func id(_ l: Org02List) -> String { VirtualFolder.list(.org02(l)).id }
    static func searchList(_ f: SearchFolderSpec) -> Org02List? { f.id.map { .searchFolder(id: $0, mailbox: f.mailbox) } }
    /// List selection set the folder id directly (classic skin): load the search folder's rows.
    static func selectionChanged(_ id: String?, _ o: Organise02) {
        guard let id, case .list(.org02(.searchFolder(let sid, _)))? = VirtualFolder(id: id),
              let f = o.searchFolders.first(where: { $0.id == sid }) else { return }
        Task { await o.refreshSearchFolder(f) }
    }
}

/// Classic skin.
struct Org02SidebarSection: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let o = Organise02.shared
        Section(L("Views")) {
            ForEach(Org02Sidebar.views(o), id: \.self) { l in
                Label(L(l.title), systemImage: l.symbol).tag(Optional(Org02Sidebar.id(l)))
            }
        }
        Section {
            ForEach(o.searchFolders) { f in
                if let l = Org02Sidebar.searchList(f) {
                    Label(f.displayName, systemImage: l.symbol).tag(Optional(Org02Sidebar.id(l)))
                        .contextMenu { Org02SearchFolderMenu(folder: f) }
                }
            }
            if let e = o.searchFolderError { Text(e).font(.caption).foregroundStyle(.secondary) }
        } header: {
            HStack {
                Text(L("Search Folders"))
                Spacer()
                Button { o.editingSearchFolder = SearchFolderEditorState(defaultSource: app.mail.inboxId) } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless).help(L("New search folder")).accessibilityLabel(L("New search folder"))
            }
        }
        .onChange(of: app.mail.selectedFolderId) { _, id in Org02Sidebar.selectionChanged(id, o) }
    }
}

/// niivo skin.
struct Org02SidebarBlock: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var body: some View {
        let o = Organise02.shared, mail = app.mail
        MonoLabel(L("Views"), color: skin.ink, wide: true, weight: .medium)
            .padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
        ForEach(Org02Sidebar.views(o), id: \.self) { l in row(L(l.title), l.symbol, id: Org02Sidebar.id(l), mail: mail) { mail.openVirtual(.list(.org02(l))) } }
        HStack {
            MonoLabel(L("Search Folders"), color: skin.ink, wide: true, weight: .medium).accessibilityAddTraits(.isHeader)
            Spacer()
            Button { o.editingSearchFolder = SearchFolderEditorState(defaultSource: mail.inboxId) } label: { NSymbol("plus", size: 11, label: L("New search folder")) }
                .buttonStyle(.plain).foregroundStyle(skin.muted).help(L("New search folder"))
        }
        .padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 6)
        ForEach(o.searchFolders) { f in
            if let l = Org02Sidebar.searchList(f) {
                row(f.displayName, l.symbol, id: Org02Sidebar.id(l), mail: mail) { o.open(searchFolder: f) }
                    .contextMenu { Org02SearchFolderMenu(folder: f) }
            }
        }
    }

    private func row(_ title: String, _ symbol: String, id: String, mail: MailModel, action: @escaping () -> Void) -> some View {
        let selected = mail.selectedFolderId == id
        return Button(action: action) {
            HStack(spacing: 9) {
                NSymbol(symbol, size: 13).foregroundStyle(selected ? skin.ink : skin.muted).frame(width: 18)
                Text(title).font(skin.sans(NV.Size.body, selected ? .medium : .regular)).foregroundStyle(skin.ink)
                Spacer(minLength: 4)
            }
            .padding(.leading, 16).padding(.trailing, 14).padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .nRow(selected: selected, hoverKey: AnyHashable("org02:" + id), divider: false, skin: skin)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct Org02SearchFolderMenu: View {
    @Environment(AppModel.self) private var app
    var folder: SearchFolderSpec
    var body: some View {
        let o = Organise02.shared
        Button(L("Open Search Folder")) { o.open(searchFolder: folder) }
        Button(L("Edit…")) { o.editingSearchFolder = SearchFolderEditorState(folder, defaultSource: app.mail.inboxId) }
        Divider()
        Button(L("Delete Search Folder"), role: .destructive) { Task { await o.delete(searchFolder: folder) } }
    }
}

extension MailModel {
    /// ORG02: the own mailbox's Inbox id (default search-folder source).
    var inboxId: String? { (folders["me"] ?? []).first { $0.wellKnown == .inbox }?.id }
}

// MARK: - Row menu + marks

struct Org02RowMenu: View {
    @Environment(AppModel.self) private var app
    var row: MailRow
    var body: some View {
        let o = Organise02.shared
        Divider()
        Button(o.isPinned(row.message) ? L("Unpin") : L("Pin to Top")) { o.togglePin(row) }
        Button(o.noteIds.contains(row.id) ? L("Edit Private Note…") : L("Add Private Note…")) { o.openNote(row) }
        if o.screenerOn, !row.policy.redactDetails, let a = row.message.from?.address, !a.isEmpty {
            Menu(L("Screener")) {
                Button(L("Allow %@", a)) { o.decide(a, .allow) }
                Button(L("Block %@ (hide on this Mac)", a)) { o.decide(a, .block) }
                Button(L("Clear Decision")) { o.decide(a, nil) }
            }
        }
    }
}

/// Bundle header above a bundle's head row; pin / note marks on the row.
struct Org02RowHeader: View {
    var row: MailRow
    var body: some View {
        if let b = row.org02?.bundle, b.isHead {
            Button { Organise02.shared.toggleBundle(b.key) } label: {
                HStack(spacing: 6) {
                    Image(systemName: b.expanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    Text(b.title).font(.caption.weight(.semibold)).lineLimit(1)
                    Text("\(b.count)").font(.caption2).foregroundStyle(.secondary)
                    if b.unread > 0 { Text(L("%lld unread", b.unread)).font(.caption2).foregroundStyle(.secondary) }
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.top, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel((b.expanded ? L("Collapse bundle %@", b.title) : L("Expand bundle %@", b.title)) + ", " + L("%lld messages", b.count))
        }
    }
}

struct Org02RowMarks: View {
    var row: MailRow
    var body: some View {
        let o = Organise02.shared
        HStack(spacing: 3) {
            if row.org02?.pinned == true { Image(systemName: "pin.fill").accessibilityLabel(L("Pinned")) }
            if o.noteIds.contains(row.id) { Image(systemName: "note.text").accessibilityLabel(L("Has a private note")) }
        }
        .font(.system(size: 9)).foregroundStyle(.secondary).padding(.trailing, 6).padding(.top, 3)
    }
}

// MARK: - Reader note bar

struct Org02ReaderNoteBar: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let o = Organise02.shared, mail = app.mail
        if let r = mail.reader, mail.composer == nil, !app.trust.hidesContent {
            let row = MailRow(message: r.header, mailbox: r.mailbox, count: 1, policy: r.policy)
            HStack(spacing: 8) {
                Image(systemName: "note.text").foregroundStyle(.secondary)
                if let text = o.readerNote?.id == r.header.id ? o.readerNote?.text : nil, !text.isEmpty { Text(text).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                Spacer()
                Button(o.noteIds.contains(r.header.id) ? L("Edit Note") : L("Add Private Note")) { o.openNote(row) }
                    .buttonStyle(.borderless).font(.caption)
                    .help(L("A note only you see. Stays on this Mac, sealed; never synced, never sent to AI."))
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(.bar)
            .task(id: "\(r.header.id)|\(o.noteIds.contains(r.header.id))") { await o.loadReaderNote(r.header.id) }
        }
    }
}

// MARK: - Sheets

extension View {
    func organise02Sheets() -> some View { modifier(Org02Sheets()) }
}

private struct Org02Sheets: ViewModifier {
    func body(content: Content) -> some View {
        let o = Organise02.shared
        content
            .sheet(item: Binding(get: { o.editingSearchFolder }, set: { o.editingSearchFolder = $0 })) { s in SearchFolderEditor(state: s) }
            .sheet(item: Binding(get: { o.runRules }, set: { o.runRules = $0 })) { s in RunRulesSheet(state: s) }
            .sheet(item: Binding(get: { o.editingNote }, set: { o.editingNote = $0 })) { s in NoteEditor(state: s) }
    }
}

struct SearchFolderEditor: View {
    @Environment(AppModel.self) private var app
    @Bindable var state: SearchFolderEditorState
    var body: some View {
        let folders = (app.mail.folders["me"] ?? []).sorted { MailboxDisplay.sortKey($0) < MailboxDisplay.sortKey($1) }
        VStack(alignment: .leading, spacing: 10) {
            Text(state.id == nil ? L("New Search Folder") : L("Edit Search Folder")).font(.headline)
            TextField(L("Name"), text: $state.name)
            if state.advanced != nil {
                Text(L("Filter (OData)")).font(.caption).foregroundStyle(.secondary)
                TextField(L("Filter"), text: Binding(get: { state.advanced ?? "" }, set: { state.advanced = $0 }))
                    .font(.system(.body, design: .monospaced))
            } else {
                TextField(L("Subject contains"), text: $state.criteria.subjectContains)
                TextField(L("From (address)"), text: $state.criteria.fromAddress)
                Toggle(L("Unread only"), isOn: $state.criteria.unreadOnly)
                Toggle(L("Flagged only"), isOn: $state.criteria.flaggedOnly)
                Toggle(L("Has attachments"), isOn: $state.criteria.hasAttachments)
                Toggle(L("High importance"), isOn: $state.criteria.importantOnly)
            }
            Text(L("Search in")).font(.caption).foregroundStyle(.secondary)
            List(folders) { f in
                Toggle(f.displayName, isOn: Binding(get: { state.sources.contains(f.id) },
                                                    set: { if $0 { state.sources.insert(f.id) } else { state.sources.remove(f.id) } }))
            }
            .frame(minHeight: 140)
            Toggle(L("Include sub-folders"), isOn: $state.nested)
            Text(L("Synced with Outlook. Exchange removes search folders that aren't used for 45 days.")).font(.caption).foregroundStyle(.secondary)
            if let e = state.error { Text(e).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L("Cancel")) { Organise02.shared.editingSearchFolder = nil }.keyboardShortcut(.cancelAction)
                Button(L("Save")) {
                    state.saving = true
                    Task { _ = await Organise02.shared.save(state); state.saving = false }
                }
                .keyboardShortcut(.defaultAction).disabled(state.saving || state.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18).frame(width: 420, height: 560)
    }
}

struct RunRulesSheet: View {
    var state: RunRulesState
    var body: some View {
        let o = Organise02.shared
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Run Rules on “%@”", state.folderName)).font(.headline)
            if state.loading || state.plan == nil {
                ProgressView(L("Checking cached messages…")).controlSize(.small)
            } else if let p = state.plan {
                Text(p.isEmpty ? L("No rule would change anything here.")
                     : L("%lld messages would change", p.affected) + " " + L("(%lld moved or deleted).", p.moveSteps.count))
                Text(L("Checks the %lld messages cached on this Mac, in rule order.", p.examined) + (p.withheld > 0 ? " " + L("%lld private or unknown-label messages are not checked.", p.withheld) : ""))
                    .font(.caption).foregroundStyle(.secondary)
                List(p.outcomes, id: \.name) { r in
                    HStack(alignment: .firstTextBaseline) {
                        Text(r.name)
                        Spacer()
                        if let s = r.skipped { Text(L("Skipped: %@", s.text)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                        else { Text(L("%lld matches", r.matched)).font(.caption) }
                    }
                }
                .frame(minHeight: 160)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { o.runRules = nil }.keyboardShortcut(.cancelAction)
                Button(L("Run")) { o.confirmRunRules(state) }.keyboardShortcut(.defaultAction).disabled(state.plan?.isEmpty ?? true)
            }
        }
        .padding(18).frame(width: 460, height: 420)
    }
}

struct NoteEditor: View {
    @Bindable var state: NoteEditorState
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Private Note")).font(.headline)
            Text(state.subject).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            TextEditor(text: $state.text).font(.body).frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
            Text(L("Only on this Mac, sealed with the mail cache. Never synced, never sent to AI, not searched unless you turn that on."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if state.existed { Button(L("Delete Note"), role: .destructive) { state.text = ""; Organise02.shared.saveNote(state) } }
                Spacer()
                Button(L("Cancel")) { Organise02.shared.editingNote = nil }.keyboardShortcut(.cancelAction)
                Button(L("Save")) { Organise02.shared.saveNote(state) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 420, height: 320)
    }
}

// MARK: - View menu + settings

struct Organise02ViewCommands: View {
    var model: AppModel
    var body: some View {
        let o = Organise02.shared, mail = model.mail
        Divider()
        Picker(L("Bundles"), selection: Binding(get: { o.bundleBy }, set: { o.bundleBy = $0 })) {
            Text(L("Off")).tag(BundleKey.off)
            Text(L("By Sender")).tag(BundleKey.sender)
            Text(L("By List / Domain")).tag(BundleKey.list)
        }
        Toggle(L("Screener for First-Time Senders"), isOn: Binding(get: { o.screenerOn }, set: { o.screenerOn = $0 }))
        Toggle(L("Hide Feed from Inbox"), isOn: Binding(get: { o.hideFeed }, set: { o.hideFeed = $0 }))
        Toggle(L("Hide Paper Trail from Inbox"), isOn: Binding(get: { o.hidePaperTrail }, set: { o.hidePaperTrail = $0 }))
        Toggle(L("Search Private Notes"), isOn: Binding(get: { o.searchNotes }, set: { o.searchNotes = $0 }))
        Button(L("Run Rules on This Folder…")) { if let id = mail.selectedFolderId { o.startRunRules(folderId: id) } }
            .disabled(mail.selectedFolder == nil || mail.selectedFolder?.mailbox != "me")
        Divider()
    }
}
