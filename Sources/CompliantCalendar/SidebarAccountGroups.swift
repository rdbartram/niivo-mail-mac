import SwiftUI
import CalendarCore
import MailCore

// MULTI-ACCOUNT-PLAN step 6: the sidebar as account groups, in both skins. With more than one account, All Inboxes sits
// at the top and every account is a collapsible group (colour dot, name, unread): the focused account's group holds the
// live sidebar (Today, Favourites, Smart views, mailboxes, Groups), every other open account's group lists its folder
// favourites and top-level folders, read from **its own** session's store. A click on one of them focuses that account
// (`AccountsModel.focus` → `AppModel.focusAccount`) and opens the folder. The layout rules are pure
// (MailCore/SidebarAccounts.swift, tested); this file only reads the sessions and renders.

@MainActor @Observable
final class SidebarAccountsModel {
    static let shared = SidebarAccountsModel()
    @ObservationIgnored weak var app: AppModel?
    private(set) var collapse = SidebarCollapseState.load(.standard)
    /// Bumped when a non-focused account's store changed (background mail event, session opened / suspended / ended).
    private(set) var revision = 0
    /// The account whose folder click is being opened (its header shows progress).
    private(set) var opening: String?
    var pendingSignOut: Account?

    func refresh() { revision &+= 1 }

    func isCollapsed(_ id: String) -> Bool { collapse.isCollapsed(id) }
    func toggle(_ id: String) { collapse.toggle(id); collapse.save(.standard) }
    func setCollapsed(_ id: String, _ on: Bool) { collapse.set(id, collapsed: on); collapse.save(.standard) }
    /// A removed account leaves the persisted set.
    func prune(known: [String]) {
        let before = collapse
        collapse.prune(known: Set(known))
        if collapse != before { collapse.save(.standard) }
    }

    /// Per account, from its own session only (`rowSession`: open, unlocked, not ended). A locked, ended or tombstoned
    /// account contributes its state and nothing else.
    func input(_ id: String, app: AppModel) -> SidebarAccountInput {
        if app.trust.wipeLayout.isTombstoned(account: id) { return SidebarAccountInput(state: .removed) }
        if app.trust.isLocked || app.sessions.lockReason(id) != nil { return SidebarAccountInput(state: .locked) }
        guard let s = app.sessions.session(id) else { return SidebarAccountInput(state: .opening) }
        if s === app.session {
            // The focused account: its live blocks stay usable from the cache (also while it needs a sign-in, which the
            // footer's status row offers); only the header count is read here.
            _ = app.mail.folders
            if app.trust.hidesContent { return SidebarAccountInput(state: .locked) }
            let unread = app.mail.store.map { SidebarAccountGroups.inboxUnread(store: $0, mailboxes: Self.badgeMailboxes(app.mail.settings)) } ?? 0
            return SidebarAccountInput(state: .open, unread: unread)
        }
        if s.lifecycle.mailTokenNeedsInteraction { return SidebarAccountInput(state: .signInNeeded) }
        guard let rs = app.sessions.rowSession(id), let store = rs.mailStore else { return SidebarAccountInput(state: .opening) }
        let settings = rs.mailSettings ?? (try? store.settings()) ?? MailSettings()
        // Read only: `FavouritesList.load` would persist a first-run list into a store whose own UI never opened.
        let favs = store.sealed(FavouritesList.self, for: FavouritesList.key)?.items ?? []
        return SidebarAccountInput(state: .open, unread: SidebarAccountGroups.inboxUnread(store: store, mailboxes: Self.badgeMailboxes(settings)),
                                   folders: (try? store.folders(mailbox: "me")) ?? [], favourites: favs)
    }

    static func badgeMailboxes(_ s: MailSettings) -> [String] { MailNotifier.badgeMailboxes(s) }

    /// Theme preview only (`--theme-preview <dir> --sidebar-only`, fixtures): a canned multi-account layout. Never set
    /// outside ThemePreview.
    @ObservationIgnored var preview: SidebarAccountsLayout?

    func layout(_ app: AppModel) -> SidebarAccountsLayout {
        if let preview { return preview }
        _ = revision
        _ = MailBadge.shared.counts   // a background notifier's badge update means its store changed
        let accounts = app.accounts.accounts
        guard accounts.count > 1 else {
            return SidebarAccountGroups.layout(accounts: accounts, inputs: [:], focused: nil, collapsed: [], showAllInboxes: false, order: { _, _ in false })
        }
        var inputs: [String: SidebarAccountInput] = [:]
        for a in accounts { inputs[a.id] = input(a.id, app: app) }
        return SidebarAccountGroups.layout(accounts: accounts, inputs: inputs, focused: app.sessions.focusedId,
                                           collapsed: collapse.ids, showAllInboxes: MailListUI.shared.showUnifiedInbox,
                                           order: { MailboxDisplay.sortKey($0) < MailboxDisplay.sortKey($1) })
    }

    /// A4: accounts whose folder names / counts the main window shows (TrustWiring's visible set).
    func visibleAccounts(_ app: AppModel) -> [String] {
        guard !app.trust.isLocked else { return [] }
        return SidebarAccountGroups.visibleAccounts(accounts: app.accounts.accounts.map(\.id), focused: app.sessions.focusedId,
                                                    isOpen: { id in
            !app.trust.wipeLayout.isTombstoned(account: id) && app.sessions.rowSession(id)?.mailStore != nil
        })
    }

    /// Folder click in a group: focus its account (the existing path), then open the folder — only if focus really
    /// moved there and the folder exists in the now-focused model (`SidebarAccountGroups.openAfterFocus`).
    func open(account id: String, folderId: String?) async {
        guard let app, opening == nil else { return }
        opening = id
        defer { opening = nil }
        if app.sessions.focusedId != id { await app.accounts.focus(id, app: app) }
        let mail = app.mail
        // The adopted engine's folders can reach the model a moment after focus returns: wait briefly (still B focused).
        if let folderId {
            for _ in 0..<60 where app.sessions.focusedId == id && mail.folder(id: folderId) == nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let outcome = SidebarAccountGroups.openAfterFocus(target: id, folderId: folderId, focusedNow: app.sessions.focusedId,
                                                          contentShown: !app.trust.hidesContent && mail.store != nil,
                                                          folderExists: { mail.folder(id: $0) != nil })
        if case .select(let f) = outcome { mail.selectedFolderId = f; mail.focusListToken += 1 }
    }

    func showSettings(for id: String) {
        guard let app else { return }
        app.accounts.highlightedId = id
        app.mail.settingsTab = .accounts
        app.mail.showSettings = true
    }
}

// MARK: - Shared pieces

/// Header of one account group: colour dot, name, unread (or its state), disclosure. Context menu: Settings for this
/// account, Sign Out, Collapse / Expand.
struct SidebarAccountHeader: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    let group: SidebarAccountGroup

    var body: some View {
        let model = SidebarAccountsModel.shared
        HStack(spacing: 7) {
            NSymbol(group.collapsed ? "chevron.right" : "chevron.down", size: 9)
                .foregroundStyle(skin.muted).frame(width: 10)
                .accessibilityHidden(true)
            AccountDot(colour: group.colour, size: 9)
            Group {
                if skin.brand { MonoLabel(group.title, color: skin.ink, wide: true, weight: group.isFocused ? .semibold : .medium) }
                else { Text(group.title).font(.system(size: 12, weight: group.isFocused ? .semibold : .medium)).foregroundStyle(.primary) }
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if model.opening == group.id { ProgressView().controlSize(.mini) }
            else if let n = group.unread, n > 0 {
                Text("\(n)").font(skin.brand ? skin.mono(NV.Size.label, .medium) : .caption.monospacedDigit()).foregroundStyle(skin.muted)
            } else if let t = SidebarAccountText.state(group.state) {
                Text(t).font(skin.brand ? skin.mono(NV.Size.labelSm) : .caption2).foregroundStyle(skin.muted).lineLimit(1)
            }
        }
        .padding(.horizontal, skin.brand ? 14 : 4).padding(.top, skin.brand ? 16 : 6).padding(.bottom, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(group.id) }
        .help(group.username)
        .contextMenu { SidebarAccountMenu(group: group) }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits([.isHeader, .isButton])
        .accessibilityLabel(SidebarAccountText.label(group))
        .accessibilityValue(group.collapsed ? L("Collapsed") : L("Expanded"))
        .accessibilityAction { model.toggle(group.id) }
        .accessibilityAction(named: L("Settings for This Account…")) { model.showSettings(for: group.id) }
    }
}

struct SidebarAccountMenu: View {
    @Environment(AppModel.self) private var app
    let group: SidebarAccountGroup
    var body: some View {
        let model = SidebarAccountsModel.shared
        if !group.isFocused, group.state != .removed, group.state != .locked {
            Button(L("Open This Account")) { Task { await model.open(account: group.id, folderId: nil) } }
        }
        Button(L("Settings for This Account…")) { model.showSettings(for: group.id) }
        Button(group.collapsed ? L("Expand") : L("Collapse")) { model.toggle(group.id) }
        Divider()
        Button(L("Sign Out…"), role: .destructive) { model.pendingSignOut = app.accounts.accounts.first { $0.id == group.id } }
    }
}

enum SidebarAccountText {
    static func state(_ s: SidebarAccountState) -> String? {
        switch s {
        case .open: nil
        case .opening: L("Not open yet")
        case .locked: L("Locked")
        case .signInNeeded: L("Sign-in needed")
        case .removed: L("Removed from this Mac")
        }
    }
    static func label(_ g: SidebarAccountGroup) -> String {
        if let n = g.unread { return n > 0 ? L("%@, %lld unread", g.title, n) : g.title }
        return [g.title, state(g.state)].compactMap { $0 }.joined(separator: ", ")
    }
}

/// The rows under a non-focused group: its state (locked / sign-in / not open: nothing of its content), or its folder
/// favourites and top-level folders (untagged buttons, so a classic List selection never takes another account's id).
struct SidebarAccountRows: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    let group: SidebarAccountGroup

    var body: some View {
        let model = SidebarAccountsModel.shared
        if !group.collapsed && !group.isFocused {
            switch group.state {
            case .open:
                ForEach(group.favourites + group.folders) { r in row(r) }
            case .opening, .signInNeeded:
                Button { Task { await model.open(account: group.id, folderId: nil) } } label: {
                    NLabel(group.state == .signInNeeded ? L("Sign In Again…") : L("Open This Account"), systemImage: "arrow.right.circle", size: 12)
                        .foregroundStyle(skin.muted).padding(.leading, skin.brand ? 16 : 0).padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            case .locked:
                NLabel(L("Locked — unlock to see this account"), systemImage: "lock", size: 12)
                    .foregroundStyle(skin.muted).padding(.leading, skin.brand ? 16 : 0).padding(.vertical, 4)
            case .removed:
                NLabel(L("Removed from this Mac"), systemImage: "xmark.circle", size: 12)
                    .foregroundStyle(skin.muted).padding(.leading, skin.brand ? 16 : 0).padding(.vertical, 4)
            }
        }
    }

    private func row(_ r: SidebarFolderRow) -> some View {
        let f = r.folder
        return Button { Task { await SidebarAccountsModel.shared.open(account: r.accountId, folderId: f.id) } } label: {
            HStack(spacing: 9) {
                NSymbol(r.favourite ? "star" : MailboxDisplay.folderSymbol(f), size: 13).font(.system(size: 13, weight: .light))
                    .foregroundStyle(skin.muted).frame(width: 18)
                FolderName(folder: f, font: skin.brand ? skin.sans(NV.Size.body) : .body, color: skin.ink)
                Spacer(minLength: 4)
                if f.unreadCount > 0 {
                    Text(A11yPrefs.shared.regional.count(f.unreadCount)).font(skin.brand ? skin.mono(NV.Size.label, .medium) : .caption.monospacedDigit()).foregroundStyle(skin.muted)
                }
            }
            .padding(.leading, skin.brand ? 16 : 0).padding(.trailing, skin.brand ? 14 : 0).padding(.vertical, skin.brand ? 6 : 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(BrandRow(key: r.id))
        .help(L("Opens %@ in %@", f.displayName, group.title))
        .accessibilityLabel(f.unreadCount > 0 ? L("%@, %lld unread", f.displayName, f.unreadCount) : f.displayName)
        .accessibilityHint(L("Opens %@ in %@", f.displayName, group.title))
    }
}

private struct BrandRow: ViewModifier {
    @Environment(\.skin) private var skin
    let key: String
    func body(content: Content) -> some View {
        if skin.brand { content.nRow(selected: false, hoverKey: AnyHashable(key), divider: false, skin: skin) } else { content }
    }
}

/// All Inboxes above the groups (niivo skin: a button; classic: a List row tagged with its virtual id).
struct AllInboxesSidebarRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var body: some View {
        let mail = app.mail, v = VirtualFolder.allAccounts
        if skin.brand {
            let selected = mail.selectedFolderId == v.id
            Button { mail.openVirtual(v) } label: {
                HStack(spacing: 9) {
                    NSymbol(SmartSidebarItems.symbol(v), size: 13).font(.system(size: 13, weight: .light))
                        .foregroundStyle(selected ? skin.ink : skin.muted).frame(width: 18)
                    Text(v.title).font(skin.sans(NV.Size.body, selected ? .medium : .regular)).foregroundStyle(skin.ink)
                    Spacer(minLength: 4)
                    if MailBadge.shared.total > 0 {
                        Text("\(MailBadge.shared.total)").font(skin.mono(NV.Size.label, .medium)).foregroundStyle(selected ? skin.accentInk : skin.muted)
                    }
                }
                .padding(.leading, 16).padding(.trailing, 14).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .nRow(selected: selected, hoverKey: AnyHashable("smart:" + v.id), divider: false, skin: skin)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu { SmartSidebarMenu(view: v) }
            .padding(.top, 10)
        } else {
            Label(v.title, systemImage: SmartSidebarItems.symbol(v)).tag(Optional(v.id))
                .contextMenu { SmartSidebarMenu(view: v) }
        }
    }
}

/// Sign out of one account from its group's menu: the same removal path as Settings → Accounts → Remove.
struct SidebarSignOutDialog: ViewModifier {
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        @Bindable var model = SidebarAccountsModel.shared
        content.confirmationDialog(L("Sign out of this account?"),
                                   isPresented: Binding(get: { model.pendingSignOut != nil }, set: { if !$0 { model.pendingSignOut = nil } }),
                                   presenting: model.pendingSignOut) { account in
            Button(L("Sign Out of %@", account.username), role: .destructive) {
                Task { await app.accounts.remove(account.id, app: app); SidebarAccountsModel.shared.pendingSignOut = nil }
            }
        } message: { account in
            Text(L("This deletes %@'s mail and calendar cache and its sign-in from this Mac. Nothing on the server changes.",
                   account.username))
        }
    }
}

extension View {
    func sidebarSignOutDialog() -> some View { modifier(SidebarSignOutDialog()) }
}
