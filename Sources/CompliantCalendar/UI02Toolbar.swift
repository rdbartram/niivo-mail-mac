import SwiftUI
import AppKit
import MailCore

// UI02: customisable mail toolbar. The layout (which actions, which order) is `MailToolbarLayout` (MailCore,
// UserDefaults `mail.toolbarActions`, action names only). Rendered by both skins: the classic window toolbar
// (`MailToolbar`, MailViews.swift) and the niivo header (`MailHeaderBar`, MailShell.swift). The fixed items (new
// message, Ask, search, sync state, conversations, palette, settings, lock) are not customisable.
// Gating: every action keeps the rule it has elsewhere — print = `ReaderGates.print` (label + device) and re-checked by
// `ReaderPrint.print`; AI = `ai.enabled` / `available` / `canDraft`; triage goes through `MailChrome.run` (bulk-aware)
// or `MailModel.run`, which re-check the selection.

@MainActor @Observable
final class MailToolbarPrefs {
    static let shared = MailToolbarPrefs()
    var layout = MailToolbarLayout.load() { didSet { if layout != oldValue { layout.save() } } }
    var showCustomise = false
    private init() {}
}

extension MailToolbarAction {
    var title: String {
        switch self {
        case .reply: L("Reply")
        case .replyAll: L("Reply All")
        case .forward: L("Forward")
        case .archive: L("Archive")
        case .delete: L("Delete")
        case .move: L("Move to…")
        case .flag: L("Flag")
        case .toggleRead: L("Read / Unread")
        case .categorise: L("Categorise")
        case .snooze: L("Snooze")
        case .print: L("Print")
        case .rules: L("Rules")
        case .ai: L("AI Actions")
        }
    }

    var symbol: String {
        switch self {
        case .reply: "arrowshape.turn.up.left"
        case .replyAll: "arrowshape.turn.up.left.2"
        case .forward: "arrowshape.turn.up.right"
        case .archive: "archivebox"
        case .delete: "trash"
        case .move: "folder"
        case .flag: "flag"
        case .toggleRead: "envelope.badge"
        case .categorise: "tag"
        case .snooze: "clock"
        case .print: "printer"
        case .rules: "line.3.horizontal.decrease.circle"
        case .ai: "sparkles"
        }
    }

    var help: String {
        switch self {
        case .reply: L("Reply (R)")
        case .replyAll: L("Reply all (A)")
        case .forward: L("Forward (F)")
        case .archive: L("Archive (E)")
        case .delete: L("Delete (#)")
        case .move: L("Move to a folder")
        case .flag: L("Flag (S)")
        case .toggleRead: L("Mark read / unread (U)")
        case .categorise: L("Categorise (L)")
        case .snooze: L("Snooze (H)")
        case .print: L("Print the open message (⌘P)")
        case .rules: L("Inbox rules")
        case .ai: L("AI actions")
        }
    }
}

/// The configured actions, one view each (use inside a `ToolbarItemGroup` or an `HStack`).
struct UI02ToolbarActions: View {
    @Environment(AppModel.self) private var app
    var brand: Bool
    var body: some View {
        // `selectedRow` scans `visibleRows` (filters, threads): once per toolbar update, not once per button.
        let hasSel = app.mail.selectedRow != nil
        let marked = MailChrome.shared.marked.count
        ForEach(MailToolbarPrefs.shared.layout.actions) { a in UI02ToolbarButton(action: a, brand: brand, hasSel: hasSel, marked: marked) }
    }
}

struct UI02ToolbarButton: View {
    @Environment(AppModel.self) private var app
    var action: MailToolbarAction
    var brand: Bool
    var hasSel: Bool
    var marked: Int

    var body: some View {
        if action == .ai {
            if app.mail.ai.enabled { aiMenu }   // hidden without an AI provider, like the Ask toggle
        } else if brand {
            NIconButton(action.symbol, label: action.title, help: action.help) { perform() }
                .disabled(disabled)
                .contextMenu { UI02ToolbarContextItems() }
        } else {
            Button { perform() } label: { Label(action.title, systemImage: action.symbol) }
                .help(action.help).disabled(disabled)
        }
    }

    // MARK: gating (cheap reads only: this runs in the toolbar body)

    private var disabled: Bool {
        let mail = app.mail
        let n = marked
        switch action {
        case .reply, .replyAll, .forward: return !hasSel || n > 1
        case .snooze: return !hasSel || (brand && n > 1)
        case .archive, .delete, .flag, .toggleRead, .categorise, .move: return !hasSel
        case .print:
            guard n <= 1, let r = mail.reader else { return true }
            if ConversationHub.shared.isOpenThread(mail: mail) { return false }   // THREAD-PRINT: gated per member on click
            if ReaderGates.print(r.policy, devicePrint: app.trust.effectivePolicy(forAccount: r.accountId).allowPrint) != nil { return true }
            return r.body == nil && InlineImageStore.shared.signedBody(r.header.id) == nil
        case .rules: return app.trust.hidesContent
        case .ai: return false
        }
    }

    private func perform() {
        let mail = app.mail, chrome = MailChrome.shared
        switch action {
        case .reply: mail.run(.reply)
        case .replyAll: mail.run(.replyAll)
        case .forward: mail.run(.forward)
        case .archive: chrome.run(.archive, mail: mail)
        case .delete: chrome.run(.delete, mail: mail)
        case .flag: chrome.run(.flag, mail: mail)
        case .toggleRead: chrome.run(.toggleRead, mail: mail)
        case .categorise: chrome.run(.categorize, mail: mail)
        case .snooze: mail.run(.snooze)
        case .move:
            let ids = chrome.targets(mail)
            if !ids.isEmpty { MailListUI.shared.moving = ids }
        case .print:
            ReaderPrint.printCurrent(app: app)   // re-gated inside; THREAD-PRINT in an open conversation
        case .rules:
            mail.settingsTab = .rules; mail.showSettings = true
            Task { await mail.loadRules() }
        case .ai: break
        }
    }

    @ViewBuilder private var aiMenu: some View {
        let mail = app.mail, ai = mail.ai
        let reader = mail.reader
        let menu = Menu {
            Button(L("Summarise Thread")) { ai.showThreadHeader = true; ai.summarise() }
                .disabled(reader == nil || app.trust.hidesContent || !ai.available(.summarise))
            Button(L("AI Reply…")) { ai.aiReply() }
                .disabled(reader.map { !ai.canDraft($0) } ?? true || marked > 1)
            Button(L("Briefing")) { ai.showBriefing = true }
            Divider()
            UI02ToolbarContextItems()
        } label: {
            if brand { Image(systemName: action.symbol).font(.system(size: 13, weight: .light)) }
            else { Label(action.title, systemImage: action.symbol) }
        }
        if brand {
            menu.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 28, height: 28)
                .help(action.help).accessibilityLabel(action.title)
        } else {
            menu.help(action.help)
        }
    }
}

struct UI02ToolbarContextItems: View {
    var body: some View {
        Button(L("Customise Toolbar…")) { MailToolbarPrefs.shared.showCustomise = true }
    }
}

/// UI02 sheets on the mail root (MailRootChrome).
struct UI02Sheets: ViewModifier {
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        content.sheet(isPresented: Bindable(MailToolbarPrefs.shared).showCustomise) {
            UI02ToolbarCustomiseSheet().environment(app).skinned(app.skin)
        }
    }
}

// MARK: - Customise sheet

struct UI02ToolbarCustomiseSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        @Bindable var prefs = MailToolbarPrefs.shared
        let layout = prefs.layout
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Customise Toolbar")).font(.headline)
            Text(L("Choose the message actions the toolbar shows and their order. Drag to reorder."))
                .font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("In the toolbar")).font(.subheadline.weight(.semibold))
                    List {
                        ForEach(layout.actions) { a in
                            HStack(spacing: 8) {
                                Image(systemName: a.symbol).frame(width: 20)
                                Text(a.title)
                                Spacer()
                                Button { prefs.layout.move(a, by: -1) } label: { Image(systemName: "chevron.up") }
                                    .buttonStyle(.borderless).disabled(layout.actions.first == a)
                                    .help(L("Move left")).accessibilityLabel(L("Move left"))
                                Button { prefs.layout.move(a, by: 1) } label: { Image(systemName: "chevron.down") }
                                    .buttonStyle(.borderless).disabled(layout.actions.last == a)
                                    .help(L("Move right")).accessibilityLabel(L("Move right"))
                                Button { prefs.layout.remove(a) } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless).help(L("Remove")).accessibilityLabel(L("Remove %@", a.title))
                            }
                        }
                        .onMove { prefs.layout.move(fromOffsets: $0, toOffset: $1) }
                    }
                    .frame(minHeight: 260)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Available")).font(.subheadline.weight(.semibold))
                    List {
                        ForEach(layout.available) { a in
                            HStack(spacing: 8) {
                                Image(systemName: a.symbol).frame(width: 20)
                                Text(a.title)
                                Spacer()
                                Button { prefs.layout.add(a) } label: { Image(systemName: "plus.circle") }
                                    .buttonStyle(.borderless).help(L("Add")).accessibilityLabel(L("Add %@", a.title))
                            }
                        }
                    }
                    .frame(minHeight: 260)
                }
            }
            Text(L("AI Actions appear only when an AI provider is set up. Print follows the message's label and this Mac's policy."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(L("Restore Defaults")) { prefs.layout.reset() }.disabled(layout.isDefault)
                Spacer()
                Button(L("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560)
    }
}
