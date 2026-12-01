import Foundation
import AccountSessions
import CalendarCore
import MailCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 2: one signed-in account's live session. Owns the account's Auth, its session state (label
// scope, claims episode, Purview tenant), the auth reporting, the per-account lifecycle (sign-in-again state) and the
// live-path references (calendar service / store / sync engine, mail store / sync, label engine, notifier).
// Step 3: several sessions run at once (`AppModel.sessions`); AppModel and MailModel are the focused account's UI models
// and read these through; the others run headless (AccountSessionsLive.swift).
// Singleton buckets: AccountSessions/AccountSessions.swift.

@MainActor @Observable
final class AccountSession: HubSession {
    typealias Report = Auth.SessionEvent

    let auth: Auth
    let state: AccountSessionState
    let lifecycle: SessionLifecycle

    var accountId: String { state.accountId }
    var labelScope: LabelScope { state.labelScope }
    var purviewTenant: String? { state.purviewTenant }
    var claims: ClaimsEpisode { state.claims }

    // Step 3 (concurrent sessions): what this account's engines touch while it runs, focused or not, is its own.
    /// Per-item licence rights of this account (MIP decrypt), read by this account's label engine only.
    let rights = LicenceRightsStore()
    /// This account's label engine (its tenant's label tree, filled by its own calendar sync). Never shared.
    let compliance: CachedLabelPolicyEngine
    /// New-mail notifications and the unread count of this account (tagged with its id).
    let notifier: MailNotifier

    // Live path. Calendar: set by AppModel (goLive / open / headless open); mail: by MailModel while attached, or by
    // the headless open (AccountSessionsLive.swift) while not focused.
    var calendarService: (any CalendarService)?
    var calendarStore: LocalStore?
    var calendarSync: SyncEngine?
    var mailStore: MailStore?
    var mailSync: MailSync?
    /// What MailModel needs to adopt a running mail engine on focus (no second store, no resync).
    var mailService: GraphMailService?
    var mailThrottle: ThrottleMonitor?
    var mailMe: EmailAddress?
    var mailConfigured: [String] = []
    var mailMailboxes: [String] = ["me"]
    var mailStatus = MailSyncStatus()
    var mailSettings: MailSettings?
    /// Background loop (delta, snooze wake-ups, outbox flush) while this session isn't the focused one.
    @ObservationIgnored var backgroundLoop: Task<Void, Never>?
    /// `openHeadless` is running for this session (launch / unlock opener, focus loss, session unlock): one at a time,
    /// so two stores or engines never open on one file.
    @ObservationIgnored var headlessOpening = false
    /// Where this session's mail events go (`SessionHub.route`, installed by AppModel).
    @ObservationIgnored var route: (() -> SessionRoute)?
    /// Background mail event (not focused): installed by AppModel (notifier, sign-in state, send failures).
    @ObservationIgnored var onBackgroundMail: ((MailChange) -> Void)?

    /// Installed by `SessionHub.open`. Auth reports through `onSession`: mail-token results go to this account's
    /// lifecycle, every other result to the hub (→ the session enforcer).
    @ObservationIgnored var reportSink: ((Auth.SessionEvent) -> Void)? {
        didSet {
            let sink = reportSink, lc = lifecycle
            auth.onSession = { ev in
                if case .mailToken(_, let error) = ev {
                    if let error { lc.mailTokenFailed(error) } else { lc.mailTokenSucceeded() }
                } else {
                    sink?(ev)
                }
            }
        }
    }

    /// nil when the Auth has no signed-in account (sign-in screen): no session without an account.
    init?(auth: Auth) {
        guard let id = auth.account?.homeAccountId?.identifier else { return nil }
        let st = AccountSessionState(accountId: id)
        let lifecycle = SessionLifecycle(auth: auth, claims: st.claims)
        self.auth = auth
        state = st
        self.lifecycle = lifecycle
        compliance = CachedLabelPolicyEngine(itemRights: rights)
        notifier = MailNotifier(accountId: id)
        auth.claims = st.claims
        // LIFECYCLE-HOOK: this account's claims episode re-authenticates silently with this account's Auth; a failure
        // surfaces on this account's mail status. Silent only; the prompt comes from "Sign in again".
        st.claims.install(
            reauth: { [weak auth] claims in
                guard let auth else { throw NSError(domain: "Auth", code: 2, userInfo: [NSLocalizedDescriptionKey: L("Not signed in")]) }
                try await auth.reauthenticateForClaims(claims)
            },
            unresolved: { [weak lifecycle] claims in Task { @MainActor in await lifecycle?.claimsUnresolved(claims) } })
    }

    /// Every mail event of this account's engine, focused or not: the focused MailModel when it shows this session,
    /// this session's background handler otherwise; dropped once the session ended or while it is locked.
    func deliverMail(_ change: MailChange) {
        if case .status(let s) = change { mailStatus = s }
        switch route?() ?? .dropped {
        case .focused: lifecycle.mail?.deliver(change, from: self)
        case .background: onBackgroundMail?(change)
        case .dropped: break
        }
    }

    var isHeadlessLive: Bool { mailSync != nil && lifecycle.mail == nil }

    /// Lock (app lock or this account's session lock): stores, engines, decrypted rights go; the session stays open.
    func suspend() {
        AllInboxesModel.shared.purge(accountId)   // MULTI-ACCOUNT step 4: this account's rows / reader leave mixed views
        SidebarAccountsModel.shared.refresh()   // step 6: its sidebar group shows its state, not its folders
        AllInboxesModel.shared.app?.mail.dropComposers(ofAccount: accountId)   // step 5: its drafts leave the screen
        backgroundLoop?.cancel(); backgroundLoop = nil
        calendarSync = nil; calendarStore = nil
        mailSync = nil; mailStore = nil; mailService = nil; mailThrottle = nil
        rights.removeAll()
        notifier.reset()
    }

    func end(_ reason: SessionEndReason) {
        suspend()
        calendarService = nil
        mailMe = nil
        compliance.update(labels: [], synced: false)
        lifecycle.reset()
        route = nil; onBackgroundMail = nil
    }
}

// MARK: - Session-bound hub values (MULTI-ACCOUNT-PLAN hubs-follow-session)

/// What a session-bound hub reads through `SessionBinder.shared` (AccountSessions): its service plus the interactive
/// consent for it. Built in `AppModel.bindSessionHubs` (live: the focused session's Auth, label scope and claims
/// episode; fixtures: synthetic services) and nowhere else, so no hub keeps a service of a session that has gone.
struct HubService<S> {
    let service: S
    var grant: (() async throws -> Void)?
}

struct PresenceBinding {
    let cache: PresenceCache
    var grant: (() async throws -> Void)?
}

struct GroupsBinding {
    let service: GroupsService
    var grant: ((_ write: Bool) async throws -> Void)?
}

struct MailboxDirectoryBinding {
    let directory: MailboxDirectory
    /// Directory consent is present (probed after binding; a probe finishing after a switch is dropped).
    var lookup: Bool
    var grant: (() async throws -> Void)?
}

// MARK: - The one rebind / detach path

extension AppModel {
    /// Installed once at start: the binder detaches on every focus change (inside `SessionHub.open` / `end`) and on lock;
    /// MailModel lets go of the previous session on every focus change.
    func wireSessionHubs() {
        sessions.binder = SessionBinder.shared
        SessionBinder.shared.onDetach = { [weak self] in self?.detachSessionHubs() }
        sessions.onFocusChange = { [weak self] _ in
            self?.mail.detachSession()
            self?.driveSessions()   // step 3: every unfocused open session runs its own background loop
        }
    }

    /// Every session-bound hub drops what it showed for the previous binding (its service is already gone: the hubs
    /// read it through SessionBinder). Exhaustive, so a new hub id can't be skipped.
    func detachSessionHubs() {
        for id in SessionBoundHubID.allCases {
            switch id {
            case .people: PeopleHub.shared.detach()
            case .tasks: TasksHub.shared.detach()
            case .presence: PresenceHub.shared.detach()
            case .drive: DriveHub.shared.detach()
            case .compose: ComposeHub.shared.detach()
            case .findTime: FindTimeHub.shared.detach()
            case .groupFiles: GroupManage.shared.detach()
            case .searchFolders: Organise02.shared.detach()
            case .groups: mail.groups.reset()
            case .mailboxDirectory: mail.mailboxManager.detach()
            }
        }
    }

    /// The one path that builds the session-bound hubs' services: live, from the focused session's Auth, label scope and
    /// claims episode, once that session is live (its calendar store opened, not locked); fixtures, synthetic services on
    /// a sessionless binding. Already bound to the focused session: no-op. A session that never goes live leaves the hubs
    /// empty (the focus change detached them). Returns the binding, nil when nothing may bind.
    @discardableResult
    func bindSessionHubs() -> SessionBinding? {
        let binder = SessionBinder.shared
        if isFixtureMode {
            if let cur = binder.current, cur.accountId == nil { return cur }
            let b = binder.rebind(accountId: nil) { Self.fixtureHub($0) }
            PresenceHub.shared.bound(internalCheck: { [weak mail] a in mail?.isInternalAddress(a) })
            return b
        }
        guard mode == .live, let session, let auth, session.auth === auth, store != nil, !trust.hidesContent else { return nil }
        let before = binder.current
        let people = GraphPeopleService(token: { try await auth.peopleToken() }, claims: session.claims)
        guard let b = sessions.bindHubs(to: session, make: { Self.liveHub($0, session: session, people: people) }) else { return nil }
        guard b != before else { return b }
        PresenceHub.shared.bound(internalCheck: { [weak mail] a in mail?.isInternalAddress(a) })
        // Directory consent probe: lands only if the binding is still current (SessionBinder.set drops it otherwise).
        Task { @MainActor in
            let lookup = (try? await auth.directoryToken()) != nil
            guard var v = binder.value(.mailboxDirectory, as: MailboxDirectoryBinding.self), binder.isCurrent(b) else { return }
            v.lookup = lookup
            binder.set(.mailboxDirectory, v, for: b)
        }
        return b
    }

    /// Live services for one hub, every token / episode / label scope from `session` (never `AppModel.auth`).
    private static func liveHub(_ id: SessionBoundHubID, session: AccountSession, people: GraphPeopleService) -> Any? {
        let auth = session.auth, claims = session.claims, scope = session.labelScope
        switch id {
        case .people:
            return HubService<PeopleService>(service: people, grant: { try await auth.grantAccess(scopes: Auth.peopleScopes) })
        case .tasks:
            return HubService<TodoService>(service: GraphTodoService(token: { try await auth.todoToken() }, claims: claims),
                                           grant: { try await auth.grantAccess(scopes: Auth.todoScopes) })
        case .presence:
            let cache = PresenceCache(service: GraphPresenceService(token: { try await auth.presenceToken() }, claims: claims),
                                      resolve: { try await people.directoryIds(addresses: $0) })
            return PresenceBinding(cache: cache, grant: { try await auth.grantAccess(scopes: Auth.presenceScopes + Auth.peopleScopes) })
        case .drive:   // ONEDRIVE-HOOK: own incremental consent set (Auth.driveScopes), asked on first use
            return HubService<DriveService>(
                service: GraphDriveService(token: { try await auth.driveToken() }, labelToken: { try await auth.driveToken() },
                                           claims: claims),
                grant: { try await auth.grantAccess(scopes: Auth.driveScopes) })
        case .compose:   // COMPOSE-HOOK: autocomplete + MailTips + draft attachments; a source without consent is empty
            return GraphComposeService(mailToken: { try await auth.mailToken() }, directoryToken: { try await auth.directoryToken() },
                                       groupToken: { try await auth.groupToken(write: false) }, claims: claims) as ComposeService
        case .findTime:   // ORG2-HOOK: Find a time
            return FindTimeHub.client(auth: auth)
        case .groupFiles:   // ORG2-HOOK: group files link
            let t: GraphHTTP.TokenProvider = { try await auth.driveToken() }
            return t
        case .searchFolders:   // ORG02
            return GraphMailService(token: { try await auth.mailToken() }, labelScope: scope) as MailSearchFolderService
        case .groups:   // GROUPS-HOOK: own consent sets, label scope of this account (step 1)
            return GroupsBinding(service: GraphGroupsService(readToken: { try await auth.groupToken(write: false) },
                                                             writeToken: { try await auth.groupToken(write: true) },
                                                             claims: claims, labelScope: scope),
                                 grant: { write in try await auth.grantAccess(scopes: write ? Auth.groupWriteScopes : Auth.groupReadScopes) })
        case .mailboxDirectory:   // MAILBOXES-HOOK: lookup flips on once the directory consent probe answers
            return MailboxDirectoryBinding(
                directory: GraphMailboxDirectory(mailToken: { try await auth.mailToken() },
                                                 directoryToken: { try await auth.directoryToken() }, claims: claims),
                lookup: false, grant: { try await auth.grantAccess(scopes: Auth.directoryScopes) })
        }
    }

    /// Fixtures: synthetic services, never the network.
    private static func fixtureHub(_ id: SessionBoundHubID) -> Any? {
        switch id {
        case .people: return HubService<PeopleService>(service: FixturePeopleService())
        case .tasks: return HubService<TodoService>(service: FixtureTodoService())
        case .presence:   // synthetic ids for every address (fixture senders aren't all in the fixture directory)
            return PresenceBinding(cache: PresenceCache(service: FixturePresenceService(),
                                                        resolve: { a in Dictionary(a.map { ($0, "fx-" + $0) }, uniquingKeysWith: { x, _ in x }) }))
        case .drive: return HubService<DriveService>(service: FixtureDriveService())
        case .compose: return FixtureComposeService() as ComposeService
        case .findTime, .groupFiles: return nil   // no fixture client: Find a time falls back to local slots
        case .searchFolders: return nil   // set by MailModel.startFixtures (needs its fixture mail service)
        case .groups: return GroupsBinding(service: FixtureGroupsService())
        case .mailboxDirectory: return MailboxDirectoryBinding(directory: FixtureMailboxDirectory(), lookup: true)
        }
    }
}
