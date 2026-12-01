import Foundation

// LIFECYCLE-HOOK: one CAE / Conditional Access claims-challenge episode per account, shared by that account's Graph
// clients (mail, calendar, Drive, Groups, People and the other `GraphHTTP` users). Pure bookkeeping, no MSAL: the
// account's session (AccountSessions `AccountSessionState`) owns it and the app installs the silent re-auth
// (that account's Auth.reauthenticateForClaims) and the "sign in again" surfacing (its SessionLifecycle). There is no
// process-wide episode (MULTI-ACCOUNT-PLAN step 2): another account with the identical claims string has its own.
//
// Each Graph scope set is its own MSAL access token, so a re-auth with the claims refreshes one set only. The episode
// therefore also remembers which scope sets have been re-acquired with the claims; Auth's silent token path asks
// `claimsToApply(scopeKey:)` and sends the claims once for every set not yet refreshed in this episode.
//
// An episode is keyed by the decoded claims string. A resolved episode lasts `resolvedWindow`; the same string after
// that is a new episode (another revocation with the same `acrs` claims gets its own silent attempt). UNVERIFIED: whether Entra sends the identical claims string to
// every resource during one revocation; if not, each distinct string is its own episode (one attempt each).

public final class ClaimsEpisode: @unchecked Sendable {
    /// Silent re-auth with the claims. Throws when it didn't work (interaction needed).
    public typealias Reauth = @Sendable (String) async throws -> Void
    /// The episode needs the user: the silent attempt failed, or a retry after it was refused again.
    public typealias Unresolved = @Sendable (String) -> Void

    private enum State { case inFlight(Task<Bool, Never>), ok(Date), failed }
    public static let resolvedWindow: TimeInterval = 600

    private let lock = NSLock()
    private var reauth: Reauth?
    private var unresolved: Unresolved?
    private var claims: String?
    private var state: State = .failed
    private var refreshed: Set<String> = []
    private var _attempts = 0
    /// Set by `end()`; terminal.
    private var isEnded = false
    private let now: @Sendable () -> Date

    public init(reauth: Reauth? = nil, unresolved: Unresolved? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.reauth = reauth; self.unresolved = unresolved; self.now = now
    }

    public func install(reauth: Reauth?, unresolved: Unresolved?) {
        lock.withLock { guard !isEnded else { return }; self.reauth = reauth; self.unresolved = unresolved }
    }

    /// Silent re-auth attempts started (one per episode).
    public var attempts: Int { lock.withLock { _attempts } }
    /// The current episode's claims (nil before the first challenge).
    public var currentClaims: String? { lock.withLock { claims } }

    /// A Graph request was refused with `claims`. The first challenger of an episode starts the one silent re-auth;
    /// concurrent challengers await the same attempt. true → fetch a fresh token and retry the request once. A
    /// challenge on a failed episode re-surfaces it (idempotent downstream), so the "sign in again" state comes back
    /// if a clean mail pass cleared it while another client is still refused.
    public func challenge(_ c: String) async -> Bool {
        enum Next { case wait(Task<Bool, Never>), answer(Bool) }
        var notify: (Unresolved, String)?
        let next: Next = lock.withLock {
            if isEnded { return .answer(false) }   // the session is over: fail closed, no re-auth
            if claims == c {
                switch state {
                case .inFlight(let t): return .wait(t)
                case .ok(let at) where now().timeIntervalSince(at) <= Self.resolvedWindow: return .answer(true)
                case .ok: break   // expired: a new episode with the same claims
                case .failed:
                    if let u = unresolved { notify = (u, c) }
                    return .answer(false)
                }
            }
            claims = c; refreshed = []
            guard let reauth else {
                state = .failed
                if let u = unresolved { notify = (u, c) }
                return .answer(false)
            }
            _attempts += 1
            let t = Task<Bool, Never> { [weak self] in
                let ok: Bool
                do { try await reauth(c); ok = true } catch { ok = false }
                self?.finish(c, ok: ok)
                return ok
            }
            state = .inFlight(t)
            return .wait(t)
        }
        if let (u, c) = notify { u(c) }
        switch next {
        case .answer(let b): return b
        case .wait(let t): return await t.value
        }
    }

    private func finish(_ c: String, ok: Bool) {
        var notify: Unresolved?
        lock.withLock {
            guard claims == c, case .inFlight = state else { return }
            state = ok ? .ok(now()) : .failed
            if !ok { notify = unresolved }
        }
        notify?(c)
    }

    /// The retry after a successful re-auth was refused with the same claims: the silent route didn't satisfy them.
    /// Ends the episode's silent phase (no more retries) and surfaces it once.
    public func retryRefused(_ c: String) {
        var notify: Unresolved?
        lock.withLock {
            guard claims == c, case .ok = state else { return }
            state = .failed
            notify = unresolved
        }
        notify?(c)
    }

    /// A token for `scopeKey` was acquired with `c` (silent or interactive). Marks the episode resolved, so later
    /// challengers with the same claims retry instead of prompting again; a running silent attempt is left to finish.
    public func resolved(_ c: String, scopeKey: String) {
        lock.withLock {
            guard !isEnded else { return }   // a late token result of an ended session records nothing
            if claims != c { claims = c; refreshed = []; state = .ok(now()) }
            refreshed.insert(scopeKey)
            if case .inFlight = state { return }
            state = .ok(now())
        }
    }

    /// The claims to send with the next silent token request for `scopeKey`: the episode's claims once it is
    /// resolved (silent or interactive), until that scope set has been re-acquired with them; else nil. Never while
    /// the attempt runs or after it failed: that would be another silent attempt per token request.
    public func claimsToApply(scopeKey: String) -> String? {
        lock.withLock {
            guard !isEnded, let claims, case .ok = state, !refreshed.contains(scopeKey) else { return nil }
            return claims
        }
    }

    /// The account's session ended: forget the claims, the refreshed scope sets, the state and the installed
    /// callbacks, for good. Nothing of the episode is applied to a later token request; a silent attempt still running
    /// finishes into nothing; a late `resolved` records nothing; a later challenge fails closed. A new session of the
    /// account makes a new episode.
    public func end() {
        lock.withLock { isEnded = true; reauth = nil; unresolved = nil; claims = nil; refreshed = []; state = .failed }
    }

    /// Stable key for an MSAL scope set.
    public static func scopeKey(_ scopes: [String]) -> String { scopes.sorted().joined(separator: " ") }
}
