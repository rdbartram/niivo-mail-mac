import Foundation
import CalendarCore
import MailCore

/// LIFECYCLE-HOOK: the calendar side of the CAE claims challenge, 429 Retry-After and offline, against the real
/// GraphCalendarService + SyncEngine (MailStub supplies the response headers). The MSAL half (Auth.reauthenticateCalendar)
/// is stubbed by the engine's `reauthenticate` closure; UNVERIFIED against a live CAE revocation.
private final class CalAuthState: @unchecked Sendable {
    private let lock = NSLock()
    private var gen = 0, _reauths: [String?] = [], _posts: [String] = []
    /// Tokens of an earlier generation than this are refused (a CAE revocation of the tokens issued so far).
    private var _refuseBelow = 1
    /// true: every token is refused (the re-auth doesn't help). false: only the pre-re-auth token is.
    var alwaysRefuse = false
    var claimsHeader = true
    var throttle: String?

    func token() -> String { lock.withLock { "tok-\(gen)" } }
    func refused(_ auth: String) -> Bool {
        lock.withLock { Int(auth.replacingOccurrences(of: "Bearer tok-", with: "")).map { $0 < _refuseBelow } ?? true }
    }
    func revokeCurrent() { lock.withLock { _refuseBelow = gen + 1 } }
    func reauth(_ claims: String?) { lock.withLock { _reauths.append(claims); gen += 1 } }
    func post(_ auth: String) { lock.withLock { _posts.append(auth) } }
    var reauths: [String?] { lock.withLock { _reauths } }
    var posts: [String] { lock.withLock { _posts } }
}

@MainActor
func runCalendarAuthTests() async {
    section("Calendar: CAE claims challenge, 429 Retry-After, offline (sync status + outbox)")
    let b64 = "eyJhY2Nlc3NfdG9rZW4iOnsiYWNycyI6eyJlc3NlbnRpYWwiOnRydWUsInZhbHVlIjoiY3AxIn19fQ=="
    let claimsJSON = #"{"access_token":{"acrs":{"essential":true,"value":"cp1"}}}"#
    let challenge = #"Bearer realm="", authorization_uri="https://login.microsoftonline.com/common/oauth2/authorize", error="insufficient_claims", claims="\#(b64)""#
    let st = CalAuthState()
    let savedHandler = MailStub.handler
    defer { MailStub.handler = savedHandler }

    MailStub.handler = { req, _ in
        let path = req.url!.path, method = req.httpMethod ?? "GET"
        let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
        if let t = st.throttle { return (429, ["Retry-After": t], #"{"error":{"code":"TooManyRequests"}}"#) }
        if st.alwaysRefuse || st.refused(auth) {
            if method == "POST", path.hasSuffix("/events") { st.post(auth) }
            return (401, st.claimsHeader ? ["WWW-Authenticate": challenge] : [:], #"{"error":{"code":"InvalidAuthenticationToken"}}"#)
        }
        switch (method, path) {
        case ("GET", "/v1.0/me"): return (200, [:], #"{"displayName":"You","mail":"you@x"}"#)
        case ("GET", "/v1.0/me/calendars"):
            return (200, [:], #"{"value":[{"id":"prim","name":"Calendar","isDefaultCalendar":true,"canEdit":true,"owner":{"name":"You","address":"you@x"}}]}"#)
        case ("POST", "/v1.0/$batch"): return (200, [:], #"{"responses":[]}"#)
        case ("POST", let p) where p.hasSuffix("/events"):
            st.post(auth)
            return (201, [:], graphEvent("srv1", "2026-11-18T09:00:00.0000000", "2026-11-18T10:00:00.0000000"))
        case ("GET", let p) where p.hasSuffix("/events/srv1"):
            return (200, [:], graphEvent("srv1", "2026-11-18T09:00:00.0000000", "2026-11-18T10:00:00.0000000"))
        case ("GET", let p) where p.contains("sensitivityLabels"): return (200, [:], #"{"value":[]}"#)
        case ("GET", let p) where p.contains("calendarView"):
            return (200, [:], #"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=z"}"#)
        default: return (404, [:], #"{"error":{"code":"unexpected \#(path)"}}"#)
        }
    }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [MailStub.self]
    let svc = GraphCalendarService(token: { st.token() }, session: URLSession(configuration: cfg), labelScope: .none, claims: ClaimsEpisode())
    let prim = CalendarInfo(id: "prim", name: "Calendar", ownerName: "You", ownerAddress: "you@x", mailboxPath: "/me",
                            access: .own, canEdit: true, hexColor: nil, isDefault: true)
    let body = try! JSONSerialization.data(withJSONObject: ["subject": "Queued while revoked"])
    func engine() throws -> (SyncEngine, LocalStore) {
        let store = try mkStore()
        try store.upsert(calendars: [prim])
        _ = try store.enqueue(kind: .create, eventId: "local-1", calendarId: "prim", body: body, ifMatch: nil)
        let sync = SyncEngine(service: svc, store: store, compliance: CachedLabelPolicyEngine(), onChange: { _ in },
                              reauthenticate: { claims in st.reauth(claims) })
        return (sync, store)
    }

    // 1. Claims challenge → one silent re-auth with exactly those claims → the round (outbox first) succeeds.
    do {
        let (sync, store) = try engine()
        check(ServiceError.claimsChallenge(claimsJSON).isAuth, "claims challenge counts as an auth error")
        await sync.syncNow()
        let s = await sync.status
        check(st.reauths == [claimsJSON], "401 + insufficient_claims → one silent re-auth carrying the decoded claims (\(st.reauths))")
        check(st.posts == ["Bearer tok-0", "Bearer tok-1"], "queued create: refused once, then sent with the re-acquired token (\(st.posts))")
        check(try await sync.pendingCount() == 0 && (try store.event(id: "srv1")) != nil, "pending write not lost: POSTed after re-auth, server copy cached")
        check({ if case .idle = s { return true }; return false }(), "status healthy after the retried round (\(s))")
    } catch { check(false, "claims-challenge stub threw \(error)") }

    // 1b. The real edit path: create → kick → refused flush → the round re-authenticates and sends it.
    do {
        let store = try mkStore()
        try store.upsert(calendars: [prim])
        let sync = SyncEngine(service: svc, store: store, compliance: CachedLabelPolicyEngine(), onChange: { _ in },
                              reauthenticate: { claims in st.reauth(claims) })
        await sync.syncNow()
        st.revokeCurrent()
        let before = st.reauths.count
        let t = Date()
        let d = EventDraft(calendarId: "prim", subject: "Edit after revocation", start: t, end: t.addingTimeInterval(1800))
        _ = try await sync.create(d)
        for _ in 0..<200 where try await sync.pendingCount() > 0 { try await Task.sleep(for: .milliseconds(20)) }
        check(try await sync.pendingCount() == 0 && st.reauths.count - before == 1,
              "create → kick → claims 401 → one silent re-auth → write sent (\(st.reauths.count - before) re-auth)")
    } catch { check(false, "kick-path stub threw \(error)") }

    // 2. A token that keeps being refused: no loop, the write stays queued, the status asks for sign-in with the claims.
    do {
        st.alwaysRefuse = true
        let before = st.reauths.count
        let (sync, _) = try engine()
        await sync.syncNow()
        await sync.syncNow()   // a second challenge in the same episode
        let s = await sync.status
        check(st.reauths.count - before == 1, "second challenge in the same episode → no second silent re-auth (\(st.reauths.count - before))")
        check(s == .needsSignIn(claims: claimsJSON), "status: needs sign-in, with the claims for the sign-in sheet (\(s))")
        check(await sync.pendingClaims == claimsJSON, "pending claims exposed for \"Sign in again\"")
        let q = try await sync.pendingCount()
        check(q == 1, "outbox intact after repeated refusals (\(q) queued)")
        await sync.signedInAgain()
        await sync.syncNow()
        check(st.reauths.count - before == 2, "explicit sign-in starts a new episode (one more silent try)")
        st.claimsHeader = false
        let (plain, _) = try engine()
        await plain.syncNow()
        let plainStatus = await plain.status
        check(st.reauths.last == .some(nil) && plainStatus == .needsSignIn(claims: nil),
              "plain 401 (no claims) → silent forced refresh, then \"Sign-in required\"")
        st.claimsHeader = true; st.alwaysRefuse = false
    } catch { check(false, "refused-token stub threw \(error)") }

    // 3. 429 with Retry-After → throttled until now + Retry-After, no inline sleep, no request before then.
    do {
        st.throttle = "120"
        let (sync, _) = try engine()
        let t0 = Date()
        await sync.syncNow()
        let s = await sync.status
        let took = Date().timeIntervalSince(t0)
        if case .throttled(let until, _) = s {
            check(abs(until.timeIntervalSince(t0) - 120) < 5, "429 Retry-After: 120 → throttled until ≈ now + 120 s")
        } else { check(false, "429 → throttled status (\(s))") }
        check(took < 5, "a long Retry-After isn't slept inside the request (\(String(format: "%.1f", took)) s)")
        let n = MailStub.captured().count
        await sync.syncNow()
        let s2 = await sync.status
        check(MailStub.captured().count == n && s2 == s, "no request goes out before Retry-After; still throttled")
        check(try await sync.pendingCount() == 1, "write stays queued while throttled")
        let short = try await { () async throws -> ServiceError? in
            do { try await GraphCalendarService.backOff(nil, status: 503, attempt: 3, of: 4); return nil }
            catch let e as ServiceError { return e }
        }()
        check(short == .http(503, "unavailable"), "bare 503 on the last attempt stays an HTTP error, not throttled")
        check(CalendarSourceError(ServiceError.throttled(until: t0)) == .throttled
              && CalendarSourceError(ServiceError.claimsChallenge(claimsJSON)) == .signInRequired,
              "added calendars: throttled / CAE get their own messages (not \"needs consent\")")
        st.throttle = nil
    } catch { check(false, "429 stub threw \(error)") }

    // 4. Offline: its own state, cache kept.
    do {
        let fx = FixtureCalendarService(anchor: Date(), eventsPerCalendarPerWeek: 1, weeks: 0...0)
        let sync = SyncEngine(service: fx, store: try mkStore(), compliance: CachedLabelPolicyEngine(), onChange: { _ in })
        await sync.syncNow()
        fx.simulateOffline = true
        await sync.syncNow()
        let s = await sync.status
        check({ if case .offline(let d) = s { return d != nil }; return false }(), "offline → offline state with the last sync time (\(s))")
    } catch { check(false, "offline fixture threw \(error)") }

    // Mail side: the throttled summary names the time it lifts.
    let until = Date().addingTimeInterval(300)
    check(MailSyncHealth.throttled(until: until).title.contains("until"), "mail throttled summary says \"until hh:mm\"")
}
