import SwiftUI
import CalendarCore
import MailCore
import TrustCore

/// ACCOUNTS-HOOK: Settings → Accounts (docs/ACCOUNTS.md §6). List, add (browser sign-in), remove, reorder, colour,
/// default, switch.
struct AccountsSettings: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let acc = app.accounts
        @Bindable var a = acc
        Form {
            Section(L("Accounts")) {
                if acc.unreadable {
                    Text(L("The account list is locked. Unlock niivo mail to manage accounts."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if acc.accounts.isEmpty {
                    Text(L("No accounts yet.")).foregroundStyle(.secondary)
                }
                ForEach(Array(acc.accounts.enumerated()), id: \.element.id) { i, account in
                    AccountRow(account: account, index: i, count: acc.accounts.count)
                }
            }
            Section {
                Button {
                    Task { await acc.add(app: app) }
                } label: { NLabel(acc.busy ? L("Waiting for sign-in…") : L("Add Account…"), systemImage: "plus", size: 13) }
                .disabled(acc.busy || app.auth == nil || acc.unreadable || !acc.loaded)
                if let e = acc.errorText {
                    Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                if let url = acc.consentURL {
                    HStack {
                        Button(L("Copy Approval Link")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                        Button(L("Open in Browser")) { NSWorkspace.shared.open(url) }
                    }
                }
                Text(L("Adding an account opens the Microsoft sign-in page in your browser. Each account keeps its own encrypted cache, sensitivity labels and policies. Content never moves between accounts."
                     ))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { if !acc.loaded { acc.load(keyring: app.trust.keyring, auth: app.auth) } }
        .confirmationDialog(L("Remove this account?"), isPresented: Binding(get: { a.pendingRemoval != nil },
                                                                        set: { if !$0 { a.pendingRemoval = nil } }),
                            presenting: a.pendingRemoval) { account in
            Button(L("Remove %@", account.username), role: .destructive) {
                Task { await acc.remove(account.id, app: app); acc.pendingRemoval = nil }
            }
        } message: { account in
            Text(L("This deletes %@'s mail and calendar cache and its sign-in from this Mac. Nothing on the server changes.",
                 account.username))
        }
    }
}

private struct AccountRow: View {
    @Environment(AppModel.self) private var app
    let account: Account
    let index: Int
    let count: Int

    var body: some View {
        let acc = app.accounts
        let expanded = Binding(get: { acc.highlightedId == account.id },
                               set: { acc.highlightedId = $0 ? account.id : (acc.highlightedId == account.id ? nil : acc.highlightedId) })
        DisclosureGroup(isExpanded: expanded) {
            AccountDetails(account: account)
        } label: {
            header(acc)
        }
        .padding(.vertical, 2)
        .background(acc.highlightedId == account.id ? Color.accentColor.opacity(0.06) : .clear)
    }

    private func header(_ acc: AccountsModel) -> some View {
        HStack(spacing: 10) {
            AccountDot(colour: account.colour, size: 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.title).font(.system(size: 13, weight: .medium))
                    if acc.registry.defaultAccount?.id == account.id {
                        Text(L("Default")).font(.caption2).foregroundStyle(.secondary)
                    }
                    if acc.activeId == account.id {
                        Text(L("Open (account)")).font(.caption2).foregroundStyle(.tint)
                    }
                }
                Text(account.username).font(.caption).foregroundStyle(.secondary)
                // Step 6: status line (from its own session) + its shortcut.
                HStack(spacing: 6) {
                    Text(AccountSettingsText.status(SidebarAccountsModel.shared.input(account.id, app: app).state,
                                                    focused: acc.activeId == account.id))
                    if let c = AccountShortcuts.chord(forIndex: index) { Text(verbatim: c.description).monospaced() }
                    Text(account.provider.displayName + (account.tenantId.map { L(" · tenant %@…", String($0.prefix(8))) } ?? ""))
                }
                .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            if acc.activeId != account.id {
                Button(L("Open This Account")) { Task { await acc.switchTo(account.id, app: app) } }
                    .disabled(acc.switching)
            }
            Menu {
                if acc.activeId != account.id {
                    Button(L("Open This Account")) { Task { await acc.switchTo(account.id, app: app) } }
                }
                if acc.registry.defaultAccount?.id != account.id {
                    Button(L("Make Default")) { acc.makeDefault(account.id) }
                }
                Menu(L("Colour")) {
                    ForEach(AccountColour.allCases, id: \.self) { c in
                        Button(c.title) { acc.setColour(c, for: account.id) }
                    }
                }
                Divider()
                Button(L("Move Up")) { acc.move(account.id, by: -1) }.disabled(index == 0)
                Button(L("Move Down")) { acc.move(account.id, by: 1) }.disabled(index == count - 1)
                Divider()
                Button(L("Remove…"), role: .destructive) { acc.pendingRemoval = account }
            } label: { NSymbol("ellipsis.circle", size: 14, label: L("Account actions")) }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }
}

/// Step 6: one account's policy summary (its own tenant policy, A1) and its delegate / shared mailboxes.
private struct AccountDetails: View {
    @Environment(AppModel.self) private var app
    let account: Account
    var body: some View {
        let p = app.trust.policy(forAccount: account.id)
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Policy")).font(.caption.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                row(L("Device profile"), p.profile == .byod ? L("Personal Mac (BYOD) policy") : L("Managed Mac policy"))
                row(L("AI"), AccountSettingsText.ai(p.aiAccess))
                row(L("Screen capture"), p.allowScreenCapture ? L("Allowed") : L("Blocked"))
                row(L("Copy out"), p.allowCopyOut ? L("Allowed") : L("Blocked"))
                row(L("Offline cache"), L("%lld days", p.cacheWindowMaxDays))
            }
            .font(.caption)
            Text(L("Delegate and shared mailboxes")).font(.caption.weight(.semibold)).padding(.top, 4)
            let rows = delegateRows()
            if rows.isEmpty {
                Text(L("None. Add one from the sidebar (Add Mailbox…) while this account is open."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(rows) { r in
                    HStack(spacing: 6) {
                        MailboxBadge(mailbox: r.mailbox, size: 14)
                        Text(r.mailbox).font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(AccountSettingsText.kind(r.kind)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Text(L("Each account keeps its own policy, labels and mailboxes. A delegate or shared mailbox belongs to the account that opened it."))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.leading, 20).padding(.vertical, 4)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow { Text(k).foregroundStyle(.secondary); Text(v) }
    }

    /// From the account's own session (focused: the UI model; other open accounts: their session's settings).
    private func delegateRows() -> [AccountMailboxRow] {
        if app.sessions.focusedId == account.id {
            return AccountMailboxes.rows(mailboxes: app.mail.mailboxes, identities: app.mail.settings.identities)
        }
        guard let s = app.sessions.rowSession(account.id) else { return [] }
        return AccountMailboxes.rows(mailboxes: s.mailMailboxes, identities: s.mailSettings?.identities ?? [])
    }
}

enum AccountSettingsText {
    static func status(_ s: SidebarAccountState, focused: Bool) -> String {
        switch s {
        case .open: focused ? L("Open in this window") : L("Syncing in the background")
        case .opening: L("Not open yet")
        case .locked: L("Locked")
        case .signInNeeded: L("Sign-in needed")
        case .removed: L("Removed from this Mac")
        }
    }
    static func ai(_ a: TrustAIAccess) -> String {
        switch a {
        case .off: L("Off")
        case .metadataOnly: L("Metadata only")
        case .followLabels: L("Follows sensitivity labels")
        }
    }
    static func kind(_ k: AccountMailboxRow.Kind) -> String {
        switch k {
        case .delegate: L("Delegate")
        case .shared: L("Shared")
        case .opened: L("Opened")
        }
    }
}

struct AccountDot: View {
    let colour: AccountColour
    var size: CGFloat = 8
    var body: some View {
        Circle().fill(Color(nsColor: colour.color)).frame(width: size, height: size)
            .accessibilityLabel(L("Account colour %@", colour.title))
    }
}

/// The registered accounts as checkable menu items (focused one checked); picking one runs the existing focus path
/// (`AccountsModel.switchTo` → `AppModel.switchAccount` / `focusAccount`). View → Account, so switching never depends
/// on Mail being open. Step 6: ⌥⇧⌘1…9 in registry order (`AccountShortcuts`; the sidebar groups are the click route).
struct AccountPickerItems: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let acc = app.accounts
        ForEach(Array(acc.accounts.enumerated()), id: \.element.id) { i, account in
            Toggle(isOn: Binding(get: { acc.activeId == account.id },
                                 set: { on in if on { Task { await acc.switchTo(account.id, app: app) } } })) {
                Text(account.title)
            }
            .help(account.username)
            .disabled(acc.switching)
            .accountShortcut(i)
        }
    }
}

extension View {
    /// ⌥⇧⌘(N+1) for the account at registry index N (none past the ninth).
    @ViewBuilder func accountShortcut(_ index: Int) -> some View {
        if let c = AccountShortcuts.chord(forIndex: index), let ch = c.key.first {
            keyboardShortcut(KeyEquivalent(ch), modifiers: EventModifiers(c.modifiers))
        } else { self }
    }
}

extension EventModifiers {
    init(_ m: ShortcutModifiers) {
        var e: EventModifiers = []
        if m.contains(.command) { e.insert(.command) }
        if m.contains(.option) { e.insert(.option) }
        if m.contains(.control) { e.insert(.control) }
        if m.contains(.shift) { e.insert(.shift) }
        self = e
    }
}

/// View → Account: the same picker in the menu bar (works whatever state Mail is in).
struct AccountViewCommands: View {
    let model: AppModel
    var body: some View {
        if model.accounts.registry.isMultiAccount {
            Menu(L("Account")) { AccountPickerItems() }
                .environment(model)
        }
    }
}
