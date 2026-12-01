import Foundation
import Observation
import CalendarCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 2: one signed-in account's session state and the hub that holds the sessions. Still ONE live
// session at a time (step 3 runs several). UI-free, so CoreSelfTest drives the same code the app runs; the app's
// `AccountSession` (CompliantCalendar/AccountSession.swift) wraps an `AccountSessionState` with its Auth, services and
// stores.
//
// Policy stays per account (docs/ACCOUNTS.md A1–A4): nothing here merges anything across sessions.
//
// Singleton buckets (plan §2), unchanged in step 2 and keyed / split in step 3:
//   global:        A11yPrefs, NUI, MailChrome, MailListUI, MailFocus, MailFolderUI, ComposeHost, ReaderTools,
//                  OnboardingModel (app-wide settings and chrome, A6)
//   account-keyed: MailNotifier, SearchBoxState, PurviewPolicy, LicenceRightsStore, AttachmentPreviewStore,
//                  InlineImageStore, ListThumbnailStore, MessageWindows, ComposeHub
//   focused-only:  the rest; reset on lock / sign-out / wipe / switch (`SessionTeardown`)

/// Why a session ended. A lock is not an end: it suspends the session (stores and decrypted content go, the Auth
/// keeps refreshing for the session enforcer) and unlock reopens the same session.
public enum SessionEndReason: String, Sendable, CaseIterable {
    case signOut, wipe, switchAccount, removed
}

/// The account-owned state of one session. Made when the account's session opens, never copied from another session,
/// and nothing of it is reachable once the session ends.
public final class AccountSessionState: @unchecked Sendable {
    /// MSAL home-account identifier ("<oid>.<tid>"), byte-identical to the 0.2 `auth.accountKey` (A8).
    public let accountId: String
    /// The account's own tenant, from its home-account id.
    public let tenantId: String?
    /// Tenant every label of this account is read against (step 1: explicit, no global fallback).
    public let labelScope: LabelScope
    /// The CAE / Conditional Access claims episode this account's Graph clients share. Its own: two accounts never
    /// share one, even with the identical claims string (no process-wide episode). Ended with the session.
    public let claims: ClaimsEpisode

    private let lock = NSLock()
    private var _ended: SessionEndReason?

    public init(accountId: String) {
        self.accountId = accountId
        tenantId = Account.tenant(fromHomeAccountId: accountId)
        labelScope = LabelScope(tenantId)
        claims = ClaimsEpisode()
    }

    /// nil while the session is open.
    public var ended: SessionEndReason? { lock.withLock { _ended } }

    /// The SiteId stamped into this account's outgoing `msip_labels`. nil once the session ended, so a stale session
    /// can never stamp its tenant on another account's mail.
    public var purviewTenant: String? { ended == nil ? tenantId : nil }

    /// Called by `SessionHub.end` only. Ends the claims episode with the session: no claims, refreshed scope sets or
    /// re-auth of this account survive it.
    func markEnded(_ reason: SessionEndReason) {
        lock.withLock { if _ended == nil { _ended = reason } }
        claims.end()
    }
}

/// What the hub needs from a session (the app's `AccountSession`; a test double in CoreSelfTest).
@MainActor public protocol HubSession: AnyObject {
    associatedtype Report
    var state: AccountSessionState { get }
    /// Installed by `SessionHub.open`: every report of this session's auth goes here (the session enforcer's feed).
    var reportSink: ((Report) -> Void)? { get set }
    /// Lock: drop the stores and decrypted content; the session stays open.
    func suspend()
    /// The session is over: drop everything account-owned.
    func end(_ reason: SessionEndReason)
}

/// The signed-in sessions and which one has focus. Step 2: at most one session is open.
@MainActor @Observable
public final class SessionHub<S: HubSession> {
    /// Open sessions, in opening order (step 2: zero or one).
    public private(set) var sessions: [S] = []
    public private(set) var focusedId: String?
    /// Every open session's auth reports, tagged with the session's account id. Reports from a session that already
    /// ended still arrive (a late token result is still a fact about that account for the enforcer).
    @ObservationIgnored public var onReport: ((_ accountId: String, _ report: S.Report) -> Void)?
    /// The session-bound hubs. Every focus change detaches them synchronously, here, before any caller continues: no
    /// path that opens or ends a session (switch, sign-out, wipe, removal, an early return) can leave them on the
    /// previous account.
    @ObservationIgnored public var binder: SessionBinder?
    /// Every focus change, right after the binder detached (the app detaches MailModel from the previous session here).
    @ObservationIgnored public var onFocusChange: ((S?) -> Void)?

    public init() {}

    public var focused: S? { focusedId.flatMap(session) }
    public func session(_ id: String?) -> S? { id.flatMap { id in sessions.first { $0.state.accountId == id } } }

    /// Opens `s` and focuses it. Step 2 runs one live session: every other open session ends first (`.switchAccount`),
    /// so nothing of the previous account stays reachable from the hub. Opening an id that is already open ends the
    /// old instance too.
    public func open(_ s: S) {
        for o in sessions { end(o.state.accountId, reason: .switchAccount) }
        let id = s.state.accountId
        s.reportSink = { [weak self] r in self?.onReport?(id, r) }
        sessions.append(s)
        focusedId = id
        focusChanged()   // focus moved to `s`; its hubs bind once it is live (`bindHubs`)
    }

    private func focusChanged() {
        binder?.detach()
        onFocusChange?(focused)
    }

    /// Ends one session (no-op when it isn't open). Returns the ended session.
    @discardableResult
    public func end(_ id: String, reason: SessionEndReason) -> S? {
        guard let i = sessions.firstIndex(where: { $0.state.accountId == id }) else { return nil }
        let s = sessions.remove(at: i)
        let wasFocused = focusedId == id
        if wasFocused { focusedId = sessions.first?.state.accountId }
        s.state.markEnded(reason)
        s.end(reason)
        if wasFocused { focusChanged() }   // the focused session's hubs go with it (after it is marked ended)
        return s
    }

    public func endAll(reason: SessionEndReason) {
        for s in sessions { end(s.state.accountId, reason: reason) }
    }

    /// Lock: every open session drops its content; none ends.
    public func suspendAll() { for s in sessions { s.suspend() } }
}

// MARK: - Enforcement → session

/// What an enforcement decision means for the sessions. The app's `AppModel.enforce` switches over this, and the
/// self-test runs the real `SessionEnforcer` through it, so both use one mapping.
public enum SessionEffect: Equatable, Sendable {
    case none
    /// The active account is allowed again: leave a session lock.
    case unlock
    /// The active account needs a sign-in; content stays on screen.
    case prompt
    /// The active account's session locks (content hidden, keys leave memory).
    case lock(String)
    /// These accounts' data is wiped; an open session of one of them ends with `.wipe`.
    case wipe([String], reason: String)

    /// Inactive accounts can only be wiped (their lock / prompt applies when they become active).
    public static func of(_ action: TrustAction, account: String, active: Bool, known: [String]) -> SessionEffect {
        switch action {
        case .wipe(.account(let id), let reason): .wipe([id], reason: reason)
        // Not produced today (no device-level wipe trigger exists); kept total: every known account.
        case .wipe(.device, let reason): .wipe(Set(known + [account]).sorted(), reason: reason)
        case .lock(let reason): active ? .lock(reason) : .none
        case .reauthPrompt: active ? .prompt : .none
        case .none: active ? .unlock : .none
        }
    }
}

// MARK: - Teardown

/// When account content leaves memory.
public enum SessionTeardownTrigger: String, Sendable, CaseIterable {
    case lock, sessionLock, signOut, wipe, switchAccount, removed
}

/// Focused-only singletons that hold decrypted content of the session's account. The app runs each step through an
/// exhaustive switch (`AppModel.dropSessionContent`), so a new step can't be added without the app executing it.
public enum SessionTeardownStep: String, Sendable, CaseIterable {
    case storyHub            // StoryHub.close (Related strip, stories)
    case contextPanel        // ContextPanelHub.reset (snapshot, people, promise rows)
    case contextPanelLoads   // ContextPanelLoads.reset (expensive loads; a load finishing later is dropped)
    case promises            // PromisesModel.reset
    case knowledge           // KnowledgeHub.reset (answer card, person / matter page)
    case searchBox           // SearchBoxState.reset (box results, suggestions)
    // Account-keyed caches (hubs-follow-session): cleared on every trigger, whether or not Mail had started.
    case avatars             // AvatarCache.reset (photos, directory profiles) + HoverCardModel
    case conversation        // ConversationHub.reset (open thread, per-message readers)
    case meetingBrief        // MeetingBriefModel.close (AI brief of an event)
    case listLabelRanks      // ListLabelRanks.reset (the tenant's "Confidential" rank)
    case org02Lists          // Org02ListCache.bind(owner: nil) (Screener / Feed / Paper Trail / search-folder rows)
    case readerExtras        // ReaderExtras.dropAll (inline images, previews, thumbnails, notifications, read receipts)
    case today               // TodayModel.reset (Today cards)
    case messageWindows      // MessageWindows.readers + SearchReaderState.opened (standalone readers, decrypted)
    case calendarExtras      // CalendarExtras.reset (added calendars, groups, categories, rooms, ICS import)
    case rsvp                // RSVPState.reset (invite reply sheet)
    case inlineEventEdit     // InlineEventEdit.cancel (inline event draft)
    case triageTrainer       // TriageTrainer.reset (conversation + readers)
}

public enum SessionTeardown {
    /// Fail closed: every trigger drops every step.
    public static func steps(for trigger: SessionTeardownTrigger) -> [SessionTeardownStep] { SessionTeardownStep.allCases }
}

// MARK: - Session-bound hubs (sign-out / wipe / switch)

/// Hubs whose services are built from the focused session's Auth, label scope and claims episode. The app keeps no
/// stored copy of these services: every hub reads its service through `SessionBinder.value(_:as:)`, so a hub can't
/// hold another account's service. The app builds each one in an exhaustive switch (`AppModel.bindSessionHubs`), so a
/// new case can't be added without the app building (and detaching) it.
public enum SessionBoundHubID: String, Sendable, CaseIterable {
    case people              // PeopleHub: people, contacts, photos (People.Read, Contacts.ReadWrite)
    case tasks               // TasksHub: To Do
    case presence            // PresenceHub: presence cache (Presence.Read.All) + directory id resolve
    case drive               // DriveHub: OneDrive picker / share / copy
    case compose             // ComposeHub: autocomplete, MailTips, draft attachments
    case findTime            // FindTimeHub: findMeetingTimes client (calendar token)
    case groupFiles          // GroupManage.filesToken: group files link (drive token)
    case searchFolders       // Organise02.searchService: search folders (mail token + label scope)
    case groups              // MailModel.groups: Microsoft 365 Groups service (label scope)
    case mailboxDirectory    // MailModel.mailboxManager: shared / delegated mailbox lookup
}

/// Who the hubs' services belong to right now. `accountId` nil = sessionless (fixtures, the DEV token path). A new
/// generation on every detach / rebind, so a binding captured before a switch (or a lock) never matches again.
public struct SessionBinding: Equatable, Hashable, Sendable {
    public let accountId: String?
    public let generation: Int
    /// Owner key for account-keyed caches (e.g. MailCore `Org02ListCache`).
    public var key: String { "\(accountId ?? "sessionless")#\(generation)" }
}

/// The one place the session-bound hubs' services live. `detach()` runs synchronously inside `SessionHub.open` / `end`
/// whenever the focus changes (sign-out, wipe, switch, removal) and on lock; `rebind` runs only once the focused session
/// is live (its store opened), so a session that never goes live leaves every hub empty — never the previous
/// account's services. Reads of a value built for an older binding return nil; writes for one are dropped.
@MainActor @Observable
public final class SessionBinder {
    public static let shared = SessionBinder()

    public private(set) var current: SessionBinding?
    private var generation = 0
    private var values: [SessionBoundHubID: (binding: SessionBinding, value: Any)] = [:]
    /// Installed by the app: every hub drops its per-account UI state (lists, caches, in-flight loads). Runs after the
    /// services are gone, on every detach and before every rebind.
    @ObservationIgnored public var onDetach: (() -> Void)?

    public init() {}

    /// The hub's service for the current binding; nil when detached or when the value was built for another binding.
    public func value<T>(_ id: SessionBoundHubID, as: T.Type = T.self) -> T? {
        guard let cur = current, let v = values[id], v.binding == cur else { return nil }
        return v.value as? T
    }
    /// The binding a hub's value was built for (nil when it holds none).
    public func binding(of id: SessionBoundHubID) -> SessionBinding? {
        guard let cur = current, let v = values[id], v.binding == cur else { return nil }
        return v.binding
    }
    public func isCurrent(_ b: SessionBinding?) -> Bool { b != nil && b == current }

    /// A late write (an async probe finishing after a switch / lock) for a binding that is no longer current is dropped.
    @discardableResult
    public func set(_ id: SessionBoundHubID, _ value: Any, for b: SessionBinding) -> Bool {
        guard b == current else { return false }
        values[id] = (b, value)
        return true
    }

    /// Every hub holds no service; per-account UI state is dropped (`onDetach`).
    public func detach() {
        generation += 1
        current = nil
        values = [:]
        onDetach?()
    }

    /// Detaches, then binds every hub to `accountId` (nil = sessionless) with the values `make` builds (nil = that hub
    /// has nothing for this binding, e.g. no consent path). Returns the new binding.
    @discardableResult
    public func rebind(accountId: String?, make: (SessionBoundHubID) -> Any?) -> SessionBinding {
        detach()
        let b = SessionBinding(accountId: accountId, generation: generation)
        current = b
        for id in SessionBoundHubID.allCases { if let v = make(id) { values[id] = (b, v) } }
        return b
    }
}

extension SessionHub {
    /// Binds the session-bound hubs to `s`, built by `make`. Refused (nil) unless `s` is the focused, open session — a
    /// session the user switched away from (or that ended) never gets the hubs back. Already bound to `s`: no-op.
    @discardableResult
    public func bindHubs(to s: S, make: (SessionBoundHubID) -> Any?) -> SessionBinding? {
        guard let binder, focused === s, s.state.ended == nil else { return nil }
        if let cur = binder.current, cur.accountId == s.state.accountId { return cur }
        return binder.rebind(accountId: s.state.accountId, make: make)
    }
}
