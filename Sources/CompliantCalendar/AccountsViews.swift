import SwiftUI
import CalendarCore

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
                Text(account.provider.displayName + (account.tenantId.map { L(" · tenant %@…", String($0.prefix(8))) } ?? ""))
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
        .padding(.vertical, 2)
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

/// Sidebar group header: one row per account when more than one is signed in. The open account shows its folders and
/// shared mailboxes below (the existing sidebar); the others switch on click.
struct SidebarAccountsSwitcher: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let acc = app.accounts
        if acc.registry.isMultiAccount {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(acc.accounts) { account in
                    Button {
                        Task { await acc.switchTo(account.id, app: app) }
                    } label: {
                        HStack(spacing: 8) {
                            AccountDot(colour: account.colour)
                            Text(account.title).font(.system(size: 12, weight: acc.activeId == account.id ? .semibold : .regular))
                                .lineLimit(1)
                            Spacer()
                            if acc.activeId == account.id { NSymbol("chevron.down", size: 9, label: L("Open (account)")) }
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .help(account.username)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// The registered accounts as checkable menu items (focused one checked); picking one runs the existing switch path
/// (`AccountsModel.switchTo` → `AppModel.switchAccount`: one live session, MULTI-ACCOUNT-PLAN step 2). Used by the
/// niivo sidebar picker and View → Account, so switching never depends on Mail being open.
struct AccountPickerItems: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let acc = app.accounts
        ForEach(acc.accounts) { account in
            Toggle(isOn: Binding(get: { acc.activeId == account.id },
                                 set: { on in if on { Task { await acc.switchTo(account.id, app: app) } } })) {
                Text(account.title)
            }
            .help(account.username)
            .disabled(acc.switching)
        }
    }
}

/// niivo skin: account picker at the top of the sidebar (more than one account). The classic skin lists the accounts
/// with `SidebarAccountsSwitcher`.
struct SidebarAccountPicker: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var body: some View {
        let acc = app.accounts
        if acc.registry.isMultiAccount, let current = acc.active {
            Menu {
                AccountPickerItems()
            } label: {
                HStack(spacing: 8) {
                    AccountDot(colour: current.colour)
                    Text(acc.switching ? L("Switching account…") : current.title)
                        .font(skin.sans(NV.Size.body, .medium)).foregroundStyle(skin.ink).lineLimit(1)
                    Spacer(minLength: 4)
                    NSymbol("chevron.up.chevron.down", size: 10).foregroundStyle(skin.muted)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
            .help(current.username)
            .accessibilityLabel(L("Switch account"))
            .accessibilityValue(current.title)
        }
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
