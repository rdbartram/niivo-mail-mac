import Foundation
import CalendarCore

// MULTI-ACCOUNT-PLAN step 6: the sidebar as account groups. Pure layout rules (which groups, what each one shows, the
// unread count, persisted collapse state, the focus-then-open decision) and the account shortcut scheme, so
// CoreSelfTest drives the same code both skins render (AccountsViews.swift `SidebarAccountGroups*`).

// MARK: - Sidebar groups

/// What an account's group may show. Anything but `.open` shows the state only: no folders, no counts.
public enum SidebarAccountState: String, Sendable, Hashable, CaseIterable {
    /// Its session runs (focused or in the background) and its store is readable.
    case open
    /// Signed in, but its session hasn't opened yet (launch / unlock stagger, or never opened since launch).
    case opening
    /// App lock or this account's own session lock.
    case locked
    /// Its token needs an interactive sign-in (CAE, expired refresh token).
    case signInNeeded
    /// Wiped or revoked (tombstoned): nothing of it is left on this Mac.
    case removed

    public var showsContent: Bool { self == .open }
}

/// One account's input, read by the app from that account's own session (never the focused one's).
public struct SidebarAccountInput: Sendable, Hashable {
    public var state: SidebarAccountState
    /// `SidebarAccountGroups.inboxUnread` of its store (the number the dock badge sums).
    public var unread: Int
    /// Its own mailbox's folders ("me"), from its store.
    public var folders: [MailFolder]
    /// Its sealed favourites list, read only (never written for a non-focused store).
    public var favourites: [FavouriteItem]
    public init(state: SidebarAccountState, unread: Int = 0, folders: [MailFolder] = [], favourites: [FavouriteItem] = []) {
        self.state = state; self.unread = unread; self.folders = folders; self.favourites = favourites
    }
}

/// A folder row inside an account group. Its id is keyed by (account, folder), so two accounts' folders never collide
/// in a list selection, hover state or SwiftUI identity.
public struct SidebarFolderRow: Sendable, Hashable, Identifiable {
    public var accountId: String
    public var folder: MailFolder
    public var favourite: Bool
    public var id: String { SidebarAccountGroups.rowId(account: accountId, folderId: folder.id, favourite: favourite) }
}

public struct SidebarAccountGroup: Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var username: String
    public var colour: AccountColour
    public var isFocused: Bool
    public var collapsed: Bool
    public var state: SidebarAccountState
    /// nil unless the group may show content (`state == .open`).
    public var unread: Int?
    /// Non-focused groups only (the focused group renders the live sidebar blocks of the UI models).
    public var favourites: [SidebarFolderRow]
    public var folders: [SidebarFolderRow]
    /// The live blocks (Today, Favourites, Smart views, mailboxes, Groups) render under this header.
    public var showsLiveBlocks: Bool { isFocused && !collapsed && state == .open }
}

public struct SidebarAccountsLayout: Sendable, Hashable {
    /// false: one account — the sidebar is the plain single-account tree, no headers.
    public var grouped: Bool
    /// All Inboxes sits above the groups (more than one account and its show / hide setting on).
    public var showsAllInboxes: Bool
    public var groups: [SidebarAccountGroup]
    /// A4: accounts whose folder names / counts the main window shows (expanded, open, non-focused groups).
    public var visibleAccounts: [String] {
        groups.filter { !$0.isFocused && !$0.collapsed && $0.state == .open }.map(\.id)
    }
}

public enum SidebarAccountGroups {
    public static func rowId(account: String, folderId: String, favourite: Bool) -> String {
        (favourite ? "fav" : "folder") + "\u{1F}" + account + "\u{1F}" + folderId
    }

    /// The number shown on an account's header: unread in the Inbox of each of its mailboxes. MailNotifier's badge uses
    /// the same function, so the headers add up to the dock badge.
    public static func inboxUnread(store: MailStore, mailboxes: [String]) -> Int {
        var n = 0
        for mb in mailboxes {
            if let f = try? store.folder(wellKnown: .inbox, mailbox: mb) { n += (try? store.unreadCount(folderId: f.id)) ?? 0 }
        }
        return n
    }

    /// A4 without building the layout (TrustWiring asks on every policy read): the same rule as
    /// `SidebarAccountsLayout.visibleAccounts` — more than one account, not focused, expanded, open.
    public static func visibleAccounts(accounts: [String], focused: String?, collapsed: Set<String>,
                                       isOpen: (String) -> Bool) -> [String] {
        guard accounts.count > 1 else { return [] }
        return accounts.filter { $0 != focused && !collapsed.contains($0) && isOpen($0) }
    }

    /// - accounts: registry order (the user's).
    /// - inputs: per account; a missing input reads as `.opening` (nothing shown).
    /// - order: folder sort (the app passes `MailboxDisplay.sortKey`).
    public static func layout(accounts: [Account], inputs: [String: SidebarAccountInput], focused: String?,
                              collapsed: Set<String>, showAllInboxes: Bool,
                              order: (MailFolder, MailFolder) -> Bool) -> SidebarAccountsLayout {
        let grouped = accounts.count > 1
        let groups = accounts.map { a -> SidebarAccountGroup in
            let input = inputs[a.id] ?? SidebarAccountInput(state: .opening)
            let isFocused = a.id == focused
            let isCollapsed = grouped && collapsed.contains(a.id)
            let open = input.state.showsContent
            var favs: [SidebarFolderRow] = [], rows: [SidebarFolderRow] = []
            if open, !isFocused, !isCollapsed {
                let own = input.folders.filter { $0.mailbox == "me" }
                let byId = Dictionary(own.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
                favs = input.favourites.compactMap { item in
                    if case .folder(let id, let mb) = item, mb == "me", let f = byId[id] {
                        return SidebarFolderRow(accountId: a.id, folder: f, favourite: true)
                    }
                    return nil
                }
                // Top level only (a click opens the account, whose full tree then shows under its header).
                rows = own.filter { f in f.parentId.map { byId[$0] == nil } ?? true }.sorted(by: order)
                    .map { SidebarFolderRow(accountId: a.id, folder: $0, favourite: false) }
            }
            return SidebarAccountGroup(id: a.id, title: a.title, username: a.username, colour: a.colour, isFocused: isFocused,
                                       collapsed: isCollapsed, state: input.state, unread: open ? max(0, input.unread) : nil,
                                       favourites: favs, folders: rows)
        }
        return SidebarAccountsLayout(grouped: grouped, showsAllInboxes: grouped && showAllInboxes, groups: grouped ? groups : [])
    }

    /// After a click on account `target`'s folder the app focuses that account (`focusAccount`), then asks here. Focus
    /// can fail to move (an unsaved draft, a switch in progress, content hidden): then nothing is selected, so another
    /// account's folder id never lands in the focused account's model.
    public enum OpenOutcome: Equatable, Sendable {
        case select(String)
        case stay
    }

    public static func openAfterFocus(target: String, folderId: String?, focusedNow: String?, contentShown: Bool,
                                      folderExists: (String) -> Bool) -> OpenOutcome {
        guard focusedNow == target, contentShown, let folderId, folderExists(folderId) else { return .stay }
        return .select(folderId)
    }
}

/// Collapsed account groups, persisted per account (UserDefaults; account ids only, no content).
public struct SidebarCollapseState: Sendable, Hashable {
    public static let key = "sidebar.collapsedAccounts.v1"
    public private(set) var ids: Set<String>
    public init(ids: Set<String> = []) { self.ids = ids }

    public static func load(_ d: UserDefaults) -> SidebarCollapseState {
        SidebarCollapseState(ids: Set(d.stringArray(forKey: key) ?? []))
    }
    public func save(_ d: UserDefaults) { d.set(ids.sorted(), forKey: Self.key) }

    public func isCollapsed(_ id: String) -> Bool { ids.contains(id) }
    public mutating func set(_ id: String, collapsed: Bool) { if collapsed { ids.insert(id) } else { ids.remove(id) } }
    public mutating func toggle(_ id: String) { set(id, collapsed: !isCollapsed(id)) }
    /// Removed accounts leave the set.
    public mutating func prune(known: Set<String>) { ids = ids.intersection(known) }
}

// MARK: - Account shortcuts

/// Modifier set of a menu shortcut (UI-free mirror of SwiftUI's `EventModifiers`).
public struct ShortcutModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = Self(rawValue: 1 << 0)
    public static let option = Self(rawValue: 1 << 1)
    public static let control = Self(rawValue: 1 << 2)
    public static let shift = Self(rawValue: 1 << 3)

    public var glyphs: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "") + (contains(.shift) ? "⇧" : "") + (contains(.command) ? "⌘" : "")
    }
}

public struct ShortcutChord: Sendable, Hashable, CustomStringConvertible {
    public var key: String
    public var modifiers: ShortcutModifiers
    public init(_ key: String, _ modifiers: ShortcutModifiers) { self.key = key; self.modifiers = modifiers }
    public var description: String { modifiers.glyphs + key }
}

/// Focus account N (registry order) with ⌥⇧⌘1…9. The plan's ⌘⌥1…9 is taken (⌥⌘1–4 are the calendar views), ⌃⌘1–7 are
/// sections / People / Tasks / Directory / When / Deep, ⌘1–8 Desk surfaces and day counts, ⌃⌥ is VoiceOver's modifier
/// pair, ⇧⌘3–5 / ⌃⇧⌘3–4 are screenshots and ⌃⌥⌘8 inverts colours.
public enum AccountShortcuts {
    public static let modifiers: ShortcutModifiers = [.command, .option, .shift]
    public static let maxAccounts = 9

    /// nil past the ninth account.
    public static func chord(forIndex i: Int) -> ShortcutChord? {
        guard i >= 0, i < maxAccounts else { return nil }
        return ShortcutChord(String(i + 1), modifiers)
    }
    public static var all: [ShortcutChord] { (0..<maxAccounts).compactMap(chord(forIndex:)) }

    /// Every digit chord the app already uses (generated ones included: Desk ⌘1–8, Settings tabs ⌘1–8, day counts)
    /// plus the system's. The test checks the account chords against it and the app's literal shortcuts against it.
    public static let reserved: [ShortcutChord] = {
        var r: [ShortcutChord] = []
        r += (0...9).map { ShortcutChord(String($0), [.command]) }                     // Desk, Settings tabs, day counts, ⌘0 zoom
        r += (1...9).map { ShortcutChord(String($0), [.command, .control]) }           // sections, People, Tasks, Directory, When, Deep
        r += (1...4).map { ShortcutChord(String($0), [.command, .option]) }            // calendar views
        r += ["7", "8"].map { ShortcutChord($0, [.command, .shift]) }                  // composer lists
        r += ["3", "4", "5"].map { ShortcutChord($0, [.command, .shift]) }             // system screenshots
        r += ["3", "4"].map { ShortcutChord($0, [.command, .shift, .control]) }        // system screenshot to clipboard
        r += [ShortcutChord("8", [.command, .option, .control])]                       // system invert colours
        r += (0...9).map { ShortcutChord(String($0), [.control, .option]) }            // VoiceOver (VO + digit)
        return r
    }()
}

// MARK: - Settings → Accounts: delegate / shared mailboxes per account

/// One other mailbox an account opens (Settings → Accounts → "Delegate and shared mailboxes"). They belong to their
/// owning account (its MailSettings) and never move to another one.
public struct AccountMailboxRow: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable { case delegate, shared, opened }
    public var mailbox: String
    public var kind: Kind
    public var id: String { mailbox.lowercased() }
}

public enum AccountMailboxes {
    /// Every mailbox but the account's own ("me"), once, in the account's order: send on behalf → delegate, send as →
    /// shared, no identity → opened (read access only).
    public static func rows(mailboxes: [String], identities: [SendIdentity]) -> [AccountMailboxRow] {
        var seen = Set<String>(), out: [AccountMailboxRow] = []
        for mb in mailboxes where mb != "me" && seen.insert(mb.lowercased()).inserted {
            let mode = identities.first { $0.mailbox.caseInsensitiveCompare(mb) == .orderedSame }?.mode
            let kind: AccountMailboxRow.Kind = switch mode {
            case .sendOnBehalf: .delegate
            case .sendAs: .shared
            case .selfSend, nil: .opened
            }
            out.append(AccountMailboxRow(mailbox: mb, kind: kind))
        }
        return out
    }
}
