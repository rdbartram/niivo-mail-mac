import Foundation
import AccountSessions
import CalendarCore
import MailCore

// MULTI-ACCOUNT-PLAN step 2: one signed-in account's live session. Owns the account's Auth, its session state (label
// scope, claims episode, Purview tenant), the auth reporting, the per-account lifecycle (sign-in-again state) and the
// live-path references (calendar service / store / sync engine, mail store / sync). Still one live session at a time
// (`AppModel.sessions`); AppModel and MailModel stay the focused account's UI models and read these through.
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

    // Live path. Calendar: set by AppModel (goLive / open); mail: by MailModel while attached.
    var calendarService: (any CalendarService)?
    var calendarStore: LocalStore?
    var calendarSync: SyncEngine?
    var mailStore: MailStore?
    var mailSync: MailSync?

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
        let st = AccountSessionState(accountId: id, claims: .shared)
        let lifecycle = SessionLifecycle(auth: auth, claims: st.claims)
        self.auth = auth
        state = st
        self.lifecycle = lifecycle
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

    func suspend() {
        calendarSync = nil; calendarStore = nil
        mailSync = nil; mailStore = nil
    }

    func end(_ reason: SessionEndReason) {
        suspend()
        calendarService = nil
        lifecycle.reset()
    }
}
