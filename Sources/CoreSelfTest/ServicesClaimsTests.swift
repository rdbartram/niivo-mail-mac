import Foundation
import CalendarCore
import MailCore

/// LIFECYCLE-HOOK: CAE claims challenges on the Drive, Groups and People Graph clients (GraphHTTP) and the shared
/// ClaimsEpisode. Fake Auth: one access token per scope set (like MSAL), re-acquired only when that set's next token
/// request carries the episode's claims (Auth.token(scopes:)) or by the silent re-auth (calendar set). The MSAL half
/// is stubbed; UNVERIFIED against a live CAE revocation.
private final class SvcAuth: @unchecked Sendable {
    let ep: ClaimsEpisode
    private let lock = NSLock()
    private var gen: [String: Int] = [:], refuseBelow: [String: Int] = [:]
    private var _reauths = 0
    var silentWorks = true
    var claimsHeader = true
    /// Every token refused, re-acquired or not (the re-auth didn't satisfy the policy).
    var alwaysRefuse = false

    init() {
        ep = ClaimsEpisode()
    }

    /// Auth.token(scopes:) in miniature.
    func token(_ key: String) -> String {
        let pending = ep.claimsToApply(scopeKey: key)
        let t: String = lock.withLock {
            if pending != nil { gen[key, default: 0] += 1 }
            return "\(key)-\(gen[key, default: 0])"
        }
        if let pending { ep.resolved(pending, scopeKey: key) }
        return t
    }
    /// Auth.reauthenticateForClaims in miniature: slow enough that concurrent challengers overlap.
    func reauth(_ claims: String) async throws {
        try await Task.sleep(for: .milliseconds(80))
        lock.withLock { _reauths += 1 }
        guard silentWorks else { throw NSError(domain: "MSALErrorDomain", code: -50002) }
        lock.withLock { gen["calendar", default: 0] += 1 }
        ep.resolved(claims, scopeKey: "calendar")
    }
    /// A CAE revocation: every token issued so far is refused.
    func revokeAll() {
        lock.withLock { for k in ["calendar", "drive", "groups", "people", "groupMembership"] { refuseBelow[k] = gen[k, default: 0] + 1 } }
    }
    func refused(_ authHeader: String) -> Bool {
        let t = authHeader.replacingOccurrences(of: "Bearer ", with: "")
        guard let dash = t.lastIndex(of: "-"), let n = Int(t[t.index(after: dash)...]) else { return true }
        let k = String(t[..<dash])
        return lock.withLock { alwaysRefuse || n < refuseBelow[k, default: 0] }
    }
    var reauths: Int { lock.withLock { _reauths } }
}

private final class Hits: @unchecked Sendable {
    private let lock = NSLock(); private var n: [String: Int] = [:]
    func add(_ k: String) { lock.withLock { n[k, default: 0] += 1 } }
    func count(_ k: String) -> Int { lock.withLock { n[k, default: 0] } }
}

@MainActor
func runServicesClaimsTests() async {
    section("Drive / Groups / People: CAE claims challenge (one shared episode, retry once)")
    let b64 = "eyJhY2Nlc3NfdG9rZW4iOnsiYWNycyI6eyJlc3NlbnRpYWwiOnRydWUsInZhbHVlIjoiY3AxIn19fQ=="
    let claimsJSON = #"{"access_token":{"acrs":{"essential":true,"value":"cp1"}}}"#
    let challenge = #"Bearer realm="", authorization_uri="https://login.microsoftonline.com/common/oauth2/authorize", error="insufficient_claims", claims="\#(b64)""#
    let savedHandler = MailStub.handler
    defer { MailStub.handler = savedHandler }

    // A fresh fake Auth + episode + services per scenario.
    func world(silentWorks: Bool = true, claimsHeader: Bool = true)
        -> (SvcAuth, Hits, GraphDriveService, GraphGroupsService, GraphPeopleService, GraphCalendarService) {
        let st = SvcAuth(); st.silentWorks = silentWorks; st.claimsHeader = claimsHeader
        st.ep.install(reauth: { c in try await st.reauth(c) }, unresolved: nil)
        let hits = Hits()
        MailStub.handler = { req, _ in
            let path = req.url!.path
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            let svc = path.contains("/drive") ? "drive" : path.contains("memberOf") ? "groups" : "people"
            hits.add(svc)
            if st.refused(auth) {
                return (401, st.claimsHeader ? ["WWW-Authenticate": challenge] : [:], #"{"error":{"code":"InvalidAuthenticationToken"}}"#)
            }
            return (200, [:], #"{"value":[]}"#)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MailStub.self]
        let session = URLSession(configuration: cfg)
        let drive = GraphDriveService(token: { st.token("drive") }, labelToken: nil, session: session, claims: st.ep)
        let groups = GraphGroupsService(readToken: { st.token("groups") }, writeToken: { st.token("groups") },
                                        session: session, claims: st.ep, labelScope: .none)
        let people = GraphPeopleService(token: { st.token("people") }, session: session, photoSession: session, claims: st.ep)
        let cal = GraphCalendarService(token: { st.token("calendar") }, session: session,
                                       scopedToken: { scope in st.token(scope == .calendar ? "calendar" : "\(scope)") }, labelScope: .none,
                                       claims: st.ep)
        return (st, hits, drive, groups, people, cal)
    }

    // Each service alone: 401 + insufficient_claims → one silent re-auth → retried once → succeeds.
    do {
        let (st, hits, drive, _, _, _) = world()
        st.revokeAll()
        let ok = (try? await drive.recent()) != nil
        check(ok && st.reauths == 1 && hits.count("drive") == 2, "Drive: 401 + insufficient_claims → one silent re-auth, retried once, succeeds")
        check(st.ep.currentClaims == claimsJSON, "Drive: the decoded claims JSON keys the episode")
    }
    do {
        let (st, hits, _, groups, _, _) = world()
        st.revokeAll()
        let ok = (try? await groups.myGroups()) != nil
        check(ok && st.reauths == 1 && hits.count("groups") == 2, "Groups: 401 + insufficient_claims → one silent re-auth, retried once, succeeds")
    }
    do {
        let (st, hits, _, _, people, _) = world()
        st.revokeAll()
        let ok = (try? await people.relevantPeople(top: 5)) != nil
        check(ok && st.reauths == 1 && hits.count("people") == 2, "People: 401 + insufficient_claims → one silent re-auth, retried once, succeeds")
    }

    // Three services challenged at once: one silent re-auth; each retries with its own freshly re-acquired token.
    do {
        let (st, hits, drive, groups, people, _) = world()
        st.revokeAll()
        async let a = try? drive.recent()
        async let b = try? groups.myGroups()
        async let c = try? people.relevantPeople(top: 5)
        let (ra, rb, rc) = await (a, b, c)
        check(ra != nil && rb != nil && rc != nil, "concurrent Drive + Groups + People challenges: all succeed after the re-auth")
        check(st.reauths == 1, "concurrent challenges → exactly one silent re-auth (got \(st.reauths))")
        check(hits.count("drive") == 2 && hits.count("groups") == 2 && hits.count("people") == 2,
              "each refused request retried exactly once (per-scope token re-acquired with the claims)")
        check(st.ep.claimsToApply(scopeKey: "drive") == nil && st.ep.claimsToApply(scopeKey: "groups") == nil,
              "each scope set sends the claims once, then no more")
    }

    // Silent re-auth fails: no retry, error unchanged (.http(401) → "sign in again"), surfaced once, never re-tried.
    do {
        let log = UnresolvedLog()
        let (st, hits, drive, groups, _, _) = world(silentWorks: false)
        st.ep.install(reauth: { c in try await st.reauth(c) }, unresolved: { c in log.add(c) })
        st.revokeAll()
        var err: Error?
        do { _ = try await drive.recent() } catch { err = error }
        check((err as? MailServiceError) == .http(401, "InvalidAuthenticationToken"), "failed re-auth: same .http(401) error as before")
        check(MailboxAccessError(err!) == .needsSignIn, "failed re-auth: maps to the existing needs-sign-in state")
        check(hits.count("drive") == 1, "failed re-auth: the request is not retried")
        try? await Task.sleep(for: .milliseconds(20))
        check(log.items == [claimsJSON], "unresolved episode surfaced (→ mail status \"sign in again\")")
        var gErr: Error?
        do { _ = try await groups.myGroups() } catch { gErr = error }
        check(st.reauths == 1, "same episode, second service: no second silent attempt")
        check((gErr as? MailServiceError) == .http(401, "InvalidAuthenticationToken") && hits.count("groups") == 1,
              "failed episode, second service: .http(401), no retry")
        check(st.ep.claimsToApply(scopeKey: "groups") == nil, "failed episode: token requests don't carry the claims (no silent attempt per token)")
        check(log.items.count == 2, "a refused call on a failed episode re-surfaces it (idempotent \"sign in again\")")
    }

    // Re-auth "succeeds" but the retry is refused again: no loop, surfaced once.
    do {
        let log = UnresolvedLog()
        let (st, hits, drive, _, _, _) = world()
        st.ep.install(reauth: { c in try await st.reauth(c); st.alwaysRefuse = true }, unresolved: { c in log.add(c) })
        st.revokeAll()
        let ok = (try? await drive.recent()) != nil
        check(!ok && hits.count("drive") == 2 && st.reauths == 1, "retry refused again → one retry only, no loop")
        check(log.items == [claimsJSON], "refused retry surfaces the episode once")
    }

    // Scoped calendar token (group membership / group calendars / places): joins the episode, retried once.
    do {
        let (st, hits, drive, _, _, cal) = world()
        st.revokeAll()
        async let g = try? cal.myGroups()
        async let d = try? drive.recent()
        let (rg, rd) = await (g, d)
        check(rg != nil && rd != nil && st.reauths == 1 && hits.count("groups") == 2,
              "scoped calendar token (group membership) + Drive challenged together: one re-auth, each retried once")
    }

    // Plain 401 (no claims): unchanged, no re-auth, no retry.
    do {
        let (st, hits, drive, _, people, _) = world(claimsHeader: false)
        st.revokeAll()
        var err: Error?
        do { _ = try await drive.recent() } catch { err = error }
        check((err as? MailServiceError) == .http(401, "InvalidAuthenticationToken") && hits.count("drive") == 1 && st.reauths == 0,
              "plain 401: .http(401) thrown, no re-auth, no retry")
        _ = try? await people.relevantPeople(top: 5)
        check(st.reauths == 0 && st.ep.currentClaims == nil, "plain 401: no claims episode started")
    }

    // A resolved episode expires: the same claims string later is a new revocation → a new silent attempt.
    do {
        let clock = Clock()
        let ep = ClaimsEpisode(reauth: { _ in }, now: { clock.now })
        _ = await ep.challenge(claimsJSON)
        _ = await ep.challenge(claimsJSON)
        check(ep.attempts == 1, "same claims within the window: no new attempt")
        clock.now = clock.now.addingTimeInterval(ClaimsEpisode.resolvedWindow + 1)
        _ = await ep.challenge(claimsJSON)
        check(ep.attempts == 2, "same claims after the window: a new episode, a new silent attempt")
    }

    // Interactive sign-in resolved the episode: later challengers with the same claims retry, no second prompt path.
    do {
        let ep = ClaimsEpisode(reauth: { _ in throw NSError(domain: "x", code: 1) })
        _ = await ep.challenge(claimsJSON)                               // silent failed
        ep.resolved(claimsJSON, scopeKey: "mail")                        // "Sign in again" succeeded
        let retry = await ep.challenge(claimsJSON)
        check(retry && ep.attempts == 1, "after an interactive success the episode is resolved: retry, no new attempt")
        check(ep.claimsToApply(scopeKey: "groups") == claimsJSON && ep.claimsToApply(scopeKey: "mail") == nil,
              "unrefreshed scope sets (e.g. group calendar) still get the claims once after the interactive sign-in")
    }
}

private final class UnresolvedLog: @unchecked Sendable {
    private let lock = NSLock(); private var _items: [String] = []
    func add(_ c: String) { lock.withLock { _items.append(c) } }
    var items: [String] { lock.withLock { _items } }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock(); private var _now = Date()
    var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
}
