# Multiple M365 accounts / tenants (0.3, BACKLOG §4) — plan 2026-11-30

**Policy rule: ACCOUNTS.md A1–A4 (binding owner decision, 2026-11-20).** Every row, reader, composer and AI request
uses its own account's policy. "Most restrictive" only for window capture (`AccountPolicies.windowAllowsCapture`)
and multi-select copy-out (`allowsCopyOut(accounts:)`). `AccountsTests` §5 asserts "no strictest-wins" — keep it.

## 1. Exists vs missing
**Exists (pure, tested in `CoreSelfTest/AccountsTests.swift`):** `CalendarCore/Accounts.swift` (Account, colours,
`AccountRegistry` sealed, `AccountMigration.plan`, `AccountAuthError`) · `TrustCore/AccountPolicies.swift` ·
`MailCore/CrossAccount.swift` (`AccountTagged`, `CrossAccountForward.evaluate`, `AccountIdentityDefault`,
`AIContextScope`, `UnifiedRows`, `AccountStores`) · `OfficeTools/AccountScope.swift` (`AccountToolRouter`, MCP only) ·
`TrustCore/Enforcement.swift` (`SessionEnforcer` per account, `AccountWipeLayout`) · `MailOrganise.swift`
`UnifiedInbox` (mailboxes of one store) · `SendIdentity`, `ReplyIdentity.pick`.
**App (phase 1a, one live session):** `Auth.swift` (one shared MSAL app, `activeAccountId` static, per-account
authority, `addAccount`, `reauthenticateMail(claims:)`, CP1 opt-in), `AccountsModel.swift` (registry, add/forget/
move/colour/default/remove/switchTo), `AppModel.switchAccount` (lock-style switch), `TrustWiring.wipeAccount`,
`TrustModel` (one `policy`), `CacheKeyring` per account, `AccountsViews.swift` (Settings, `SidebarAccountsSwitcher`
only in `MailViews.swift:236`, not in MailShell), `MailboxManager` (shared/delegate mailboxes inside one account).
**Fails open with two live sessions:** label tenant defaults to the global `MIPMetadata.homeTenantId`
(GraphMailService:716/730, GraphCalendarService:434/535, LabelProvenance:36, PurviewLabelPolicy:147, MailModel:432,
OfficeTools/Backend:157); static `Auth.activeAccountId`; claims/reauth state single in `AppLifecycle.shared`;
`Organise02.shared.searchService`; one compliance engine / `PurviewPolicy.shared`; `trust.policy` for everyone.
**Not wired:** AccountPolicies, CrossAccountForward, AccountIdentityDefault, UnifiedRows, AIContextScope,
AccountToolRouter have no app call sites; From picker (`ComposerFromRow`) lists one account; `ComposerState` has no
account id; `TenantPolicySource` reads one signed document for one tenant.

## 2. Architecture (deviation from ACCOUNTS.md §8 "a MailModel per account" — call out in the PR)
~40 `.shared` singletons make N MailModels impractical. Instead:
1. **`AccountSession`** per signed-in account, headless while unlocked: Auth, GraphMailService(accountTenant:),
   MailStore, MailSync, own CachedLabelPolicyEngine + label tree, TrustPolicy, identities, claims/reauth state, lazy
   MIP context. No UI singletons. `SessionHub { sessions, focusedId, stores: AccountStores }`.
2. **One focused account** drives MailModel/AppModel (and calendar). Focus change rebinds MailModel to the open
   session — no resync; focused-only singletons reset like today.
3. Cross-account surfaces read sessions only: All Inboxes, unified search, From picker, notifications / menu-bar
   count, forward gate, agent router.
4. A row from account B opens in a reader bound to B's session (compliance, policy, body fetch, actions).
5. Calendar follows the focused account in 0.3 (no merged calendar).
Singleton buckets (comment in AccountSession.swift): global (A11yPrefs, NUI, MailChrome, MailListUI, MailFocus,
MailFolderUI, ComposeHost, ReaderTools, OnboardingModel) · account-keyed (MailNotifier, SearchBoxState,
PurviewPolicy, LicenceRightsStore, AttachmentPreviewStore, InlineImageStore, ListThumbnailStore, MessageWindows,
ComposeHub) · focused-only, reset on focus change (the rest).
**Persistence:** registry stays `accounts.sealed`; add optional `lastFocusedId` (decodeIfPresent). Launch focus =
lastFocusedId ?? default; "Default" = New Message From + where the app goes after a removal; `Auth.activeAccountId`
becomes a compatibility mirror. Delegated mailboxes stay in their owning account's MailSettings.
**MSAL:** one shared app, one `Auth` per session with an explicit id (remove the `activeAccountId` fallback for
non-first construction); account #1 keeps the app authority, others `login.microsoftonline.com/<tid>`; token per
account×scope already via `MSALSilentTokenParameters(account:)` — every service closure must capture its session's
Auth. Background sessions never prompt: "Sign in again" badge instead.
**CAE seam:** claims state moves into the session (`pendingClaims`, `needsInteraction`);
`AppLifecycle.statusChanged(_:account:)`, `reauthenticate(account:interactive:)`; `Auth.mailToken()` reports via
`onSession`. CP1 is per app, so it's only correct once every session's mail AND calendar handle claims — **merge
fix/0.3-cae-sync before concurrent sessions (step 3)**. Expected conflicts: Auth.swift, AppLifecycle.swift,
GraphCalendarService.swift, CoreSelfTest/main.swift.
**Stores:** layout unchanged (A8: `<safe>.sqlite`, `<safe>-mail.sqlite`, keyring `<safe>/<purpose>`, trust state
`acct.<safe>.*`); only AccountSession attaches/detaches stores in `AccountStores`.

## 3. UI (both skins)
- **Settings → Accounts:** status line (syncing / needs sign-in / needs admin consent + consentURL / wiped), drag
  reorder, colour menu, per-account policy summary (origin, AI tier, capture, copy-out, cache window), Remove.
- **Sidebar:** `SidebarAccountGroups` in both sidebars (MailViews:236 and MailShell). >1 account → collapsible
  groups with colour dot; focused group shows folders; others show Inbox + unread + "Open" (click focuses).
- **Colour:** dot/bar on All Inboxes and search rows, From items, reader/composer headers, window titles; account
  name as notification subtitle.
- **Switching:** ⌘⌥1…9, View → Account, sidebar. Window `sharingType` from `windowAllowsCapture(visible:)`,
  recomputed at `CompliantCalendarApp.swift:344` when the visible set changes.
- **Delegate mode:** "Delegate for" subsection per account; with Persona `.assistant` principals' inboxes join All
  Inboxes, From defaults to send-on-behalf via ReplyIdentity. Managing delegate permissions: no Graph API → stays
  Partial.

## 4. Cross-account rules
- **Policy per tenant (owner decision 2026-12-01: one signed file per tenant, same format, keyed by tenant id; a tenant with no file gets the shipped strict default):** `TenantPolicySource.load(forTenant:homeTenant:…)` — the same signed document format, keyed by tenant
  (managed prefs dict `tenantPolicyDocuments` or `trust-policy.<tid>.json(.sig)`), verified against that tenant's
  pinned keys (`tenantPolicyPinnedKeysByTenant`, forced), bound to the tenant, anti-rollback per tenant; no keyed
  document → the home tenant keeps today's single device document, every other tenant gets the strict default; not
  loaded → `TenantPolicies.strictDefault` (never looser). Done in step 3 (below).
- **Rows:** `AccountTagged<MailMessage>`; shielding/redaction/labels by the row's own account and engine; label tree
  not synced → row locked.
- **All Inboxes:** `UnifiedInbox.page(stores:before: AccountCursor?, limit:)`, order received → account id → message
  id; dedup per (account, id).
- **Search:** each account's index with its own blind-index key, merged with `UnifiedRows.merge`, shielded per row;
  `MailSearchScope.allAccounts`; recents per account (all-accounts recents in memory only).
- **AI (A5):** every context builder takes `account:` and goes through `AIContextScope.filter`; agent from All Inboxes
  needs a one-account selection ("Select messages from one account"); in-app agent uses `AccountToolRouter`.
- **Forward / From (A7):** `ComposerState.sourceAccountId` + `sendingAccountId`; grouped From picker; on From change
  and at send `CrossAccountForward.evaluate` → `.block` disables Send with reason, `.confirm` needs one acceptance
  per draft; attachments of the original same verdict; draft created in the sending account; label floor only within
  one tenant. Reply default `AccountIdentityDefault.replyIdentity(receivedBy:)` then `ReplyIdentity.pick`.
- **Notifications:** keyed by account, redacted per account policy, counts summed.
- **Multi-select copy / drag-out:** only if `allowsCopyOut(accounts:)`.

## 5. Wipe / revoke one account
Any wipe first `sessions[id]?.close(purgeMemory: true)` (stop MailSync, detach store, drop keyed singleton entries,
discard that account's open composers with a toast, release MIP), then `accountWipeExecutor(id).wipe`.
`msalRemover` uses the target session's Auth. Enforcement and the wipe-group check iterate all sessions with
`policies.policy(for:)`; `sessionLock` keyed by account (locked account hidden in mixed views, others keep running).
App lock (Touch ID / idle) stays global. Remove from Settings = same path, reason "removed", no tombstone.

## 6. Migration
`AccountMigration` already keeps id / files / keys (no copy, no resync). Sync storm: focused session first, others
sequentially after its first pass, global `ThrottleMonitor` budget; background sessions delta Inbox + Sent, backfill
only when idle. New optional fields only (registry version key). `homeTenantId` global kept write-only for the
focused account until step 1 removes its readers.

## 7. Steps (each builds, CoreSelfTest green, l10n DE/FR/IT in the same step)
1. **Remove the label-tenant default:** no defaults in LabelProvenance (`LabelScope { tenant(String), none }`),
   GraphCalendarService, GraphMailService, Accounts:277, groups service, PurviewLabelPolicy:147, MailModel:432,
   OfficeTools/Backend:157. Test T1.
   **Done 2026-12-01** (`feat/0.3-accounts-step1`). `LabelScope { tenant(String), none }` is a required parameter of
   `MIPMetadata.read` / `activeLabelId`, both `toModel`s, the batch parsers, the group-post parser, `EMLReader.read/parse`,
   and the `labelScope:` init argument of `GraphMailService` / `GraphCalendarService` / `GraphGroupsService` (no defaults,
   so a forgotten site fails to compile). `.none` keeps the first enabled label (`tenantUnknown`), so it reads as an
   unknown label, never unlabelled. Deviations: (a) the global is **not deleted**: it stays as a write-only value set in
   `AppModel.goLive` (A9 names it as the shim; zero readers in production code), deletable in step 2;
   (b) `MIPMetadata.tenant(forAccount:)` (Accounts:277) was replaced by `LabelScope(account:)` with no fallback;
   (c) extra sites outside the list: `GraphMailService.labelFromProps` (unused, deleted), the batch parsers,
   `EMLReader` (.eml viewer, now the signed-in tenant), `MailboxManager` groups service, the DEV token path in
   AppModel (`.none`; the global was never set there) and `LiveWriteProbe` (tenant from the token);
   (d) the Purview stamp SiteId now comes from `PurviewPolicy.shared.accountTenant` (set next to the global in goLive,
   still a process-wide value — make it per account in step 3); (e) MailModel's one-time label-parse cache reset is
   gated on its own `labelScope`, not the global; (f) OfficeMCP derives the scope with `Backend.labelScope(tokenFile:)`.
   T1 is in `Accounts03Tests.swift` (A vs B, fail direction at policy level, global-is-ignored regression, OfficeMCP
   token, fixture labels resolve).
2. **Extract `AccountSession` + `SessionHub`** (still one live session); MailModel `attach(session:)`; Auth reports via
   `onSession`; AppLifecycle per account. **CAE merge point.**
   **Done 2026-12-01** (`feat/0.3-accounts-step2`, two commits). 2a, extraction: new target `AccountSessions`
   (`AccountSessionState`: account id, tenant, label scope, claims episode, Purview tenant; `SessionHub`: sessions,
   focus, report fan-in, opening one ends any other; `SessionEffect`; `SessionTeardown`). App `AccountSession` owns the
   Auth, that state, the auth reporting, a per-account `SessionLifecycle` and the live-path references (calendar
   service / store / engine, mail store / sync); `MailModel.attach(session:)`. 2b, account state onto the session:
   `ClaimsEpisode.shared` deleted (one episode per session, ended with it; `claims:` required on `GraphHTTP` and every
   Graph service), `PurviewPolicy.accountTenant` is a read-through of the focused session, `MIPMetadata.homeTenantId`
   deleted. Deviations: (a) the testable part is a separate SwiftPM target (`AccountSessions`, CalendarCore + TrustCore)
   so CoreSelfTest runs the same hub / state / effect code; the app-side bindings (hub resets, onSession routing) are
   compile-enforced plus source checks, since CoreSelfTest can't link the app; (b) the stores and engines are reached
   through the session but AppModel / MailModel stay the focused account's UI models (computed read-through; fixtures and
   the DEV token path stay sessionless); (c) a lock suspends the session (its Auth keeps refreshing for the enforcer);
   sign-out, wipe and switch end it; the session opens as soon as the Auth has an account, before the launch probe, so
   a launch "prompt" lands on that account's lifecycle; (d) behaviour change: after a switch, A's "sign-in required" /
   re-auth error no longer shows for B (per-account lifecycle); (e) `Auth.mailToken` reports `.mailToken` through
   `onSession` (the session routes it to its lifecycle, the enforcer ignores it); (f) Auths that aren't a session
   (sign-in screen, inactive-account probes, re-add check) and OfficeMCP / LiveWriteProbe / the DEV token path use an
   unwired episode of their own: a claims challenge there stays an error; (g) PeopleHub reconfigures per session
   (account key + episode), so sign-out → sign-in of the same account doesn't keep services on the ended episode;
   (h) `AppModel.enforce` acts on `SessionEffect.of` (shared with the tests); (i) `AppModel.dropSessionContent` runs the
   `SessionTeardown` steps (StoryHub, ContextPanelHub + loads, PromisesModel, KnowledgeHub, SearchBoxState) on lock,
   sign-out, wipe and switch, besides the existing MailModel chains. Still process-wide until step 3: `PurviewPolicy`
   (settings, provider, composer states), `trust.policy` / `sessionLock`, the label engine, `Auth.activeAccountId`
   (mirror), and the singletons in the plan §2 buckets. Tests 1–5 of step 2 + the reworked T1 in `Accounts03Tests.swift`.
   **Follow-up 2026-12-01 (`fix/0.3-hubs-follow-session`): hubs follow the focused session.** Step 2 left
   PeopleHub / TasksHub / PresenceHub / DriveHub / ComposeHub / FindTimeHub, `GroupManage.filesToken`,
   `Organise02.shared.searchService`, `MailModel.groups` and `mailboxManager`'s directory on A's Auth after a switch
   until B's mail started (indefinitely if B never went live), `MailModel.session` was weak and unobserved, and several
   account-keyed caches outlived the switch. Now: (j) one path. `SessionBinder` (AccountSessions) holds every
   session-bound hub's service, keyed by `SessionBinding` (account id + generation); the hubs keep **no stored copy**,
   they read through `SessionBinder.shared.value(_:as:)` (`SessionBoundHubID`, 10 cases). `SessionHub.open` / `end`
   detach the binder synchronously on every focus change (switch, sign-out, wipe, removal, the early returns of
   `switchAccount`), and `suspendForLock` detaches it on lock. `AppModel.bindSessionHubs` is the only builder:
   `SessionHub.bindHubs(to:make:)` refuses a session that isn't the focused, open one, and it runs only once the
   session is live (end of a successful `openLiveStore`, which covers unlock; `startMailIfNeeded` and the lazy
   `ensurePeopleHubs` call it too and are no-ops when already bound). A session that never goes live leaves every hub
   empty. Live services take the session's Auth, claims episode and label scope, never `AppModel.auth`. Fixtures bind
   synthetic services on a sessionless binding. `detachSessionHubs` (exhaustive switch) drops each hub's per-account
   UI state. Writes after an await (People / To Do / Groups loads, photos, presence lookups, the directory consent
   probe, search-folder loads) check the binding and are dropped when it changed. `PeopleHubAccount` and the
   `configure*Live` / `configure*Fixtures` / `configureLiveExtras` paths are deleted. (k) `MailModel.session` is a
   strong, observed property with explicit `attach` (refused for an ended session) / `detachSession` (also clears the
   sessionless slots, label scope and `me`), driven by `SessionHub.onFocusChange`; `startLive` and
   `startMailIfNeeded` / `openLiveStore` re-check the session after every await, so a switch mid-start can't open A's
   store into B's session. (l) Caches: `Org02ListCache` (MailCore) is keyed by owner (the binding key) and drops
   writes for another owner; new `SessionTeardownStep`s clear `AvatarCache` + hover card, `ConversationHub` (new
   `reset`, late member loads dropped), `MeetingBriefModel`, `ListLabelRanks` (new `reset`), `Org02ListCache`,
   `ReaderExtras.dropAll` (inline images, previews, thumbnails, notifier, reader tools, read receipts) and `TodayModel`
   (new `reset`), `MessageWindows.readers` + `SearchReaderState.opened`, `CalendarExtras` (new `reset`: added calendars,
   groups, categories, rooms, ICS import), `RSVPState` (new `reset`), `InlineEventEdit` and `TriageTrainer` (new `reset`)
   on every trigger, whether or not Mail had started. A `MailSync` event of the previous session's engine is dropped
   (the engine's callback checks its owner session). Live search folders reuse Mail's own `GraphMailService` (same
   throttle) once Mail is live; before that, a bound service of their own. Behaviour change: a lock now also empties
   People, To Do, presence and compose state (rebound on unlock), and the People / To Do windows need the calendar
   store open (live session unlocked) before they have a service. Presence values and its internal/external verdicts
   go with `PresenceHub.detach`. Tests: "Accounts 0.3 hubs" in `Accounts03Tests.swift` drive the real
   `SessionBinder` / `SessionHub` / `Org02ListCache` with stub Auths of two tenants (switch, B never live, caches,
   lock / sign-out / wipe / removal), plus source checks that every hub reads through the binder.
3. **Concurrent sessions + per-account policy:** `TrustCore/TenantPolicies.swift`, `TrustModel.policies`,
   per-session TrustWiring, staggered open after unlock, focus rebind, AccountsModel `focus`/`lastFocusedId`, keyed
   singletons, window sharing. Tests T3, T8, T10.
   **Per-tenant policy part done 2026-12-01** (`feat/0.3-tenant-policy`). `TrustCore/TenantPolicies.swift`:
   `TenantPolicySource.load(forTenant:homeTenant:prefs:directory:store:now:)` (keyed material, tenant-bound pin,
   `trust.policy.maxVersion.<tid>`), `resolveHomeTenant` / `homeTenant` (forced if an account has that tenant →
   persisted → earliest account → opening session, provisional until the registry loads; persisted once), `TightenOnlyPreferences` (non-home tenants never see forced device prefs as
   forced), `TenantPolicies` (tenant → `TenantPolicyLoad`, device policy for an unloaded home, strict default otherwise,
   `accountPolicies(tenantOf:)`), `WindowTrustControls.strictest` (capture + copy-out only, two Bools so nothing else
   can be merged). App: `TrustModel.policies`, `preparePolicy(forTenant:)` at `AppModel.openSession` (one line, before
   `sessions.open`), `policy` = focused session's tenant (no session → device document), `loadedPolicy(forAccount:)` (loads an unopened
   tenant first) for `enforce`, the wipe-group cadence / check and the re-add confirmation, `windowControls` / `blocksScreenCapture` / `windowAllowsCopyOut` over the open sessions,
   `wireTenantPolicies()` (TrustWiring) reads the hub and the registry; the app lock stays on the device document.
   Deviations: (a) a missing, incomplete or rejected keyed home document falls back to the legacy single document (a
   junk `trust-policy.<home>.json` in the user-writable support dir can't switch off an MDM-delivered document); (b) the per-row consumers (~60 `trust.effectivePolicy` sites)
   still read the focused policy, which equals the owning account's while one session is live; they move to
   `policies.policy(forTenant:)` of the row / draft account with concurrent sessions; (c) the configured tenant
   (config.json) is not used for home resolution (a guest account's own tenant differs). T3 in
   `CoreSelfTest/TenantPolicyTests.swift`. Left in step 3: concurrent sessions, staggered open, focus rebind,
   AccountsModel focus, keyed singletons (incl. `PurviewPolicy`), per-session `sessionLock`, window sharing from the
   *visible* set, posture re-evaluated per tenant policy on open / focus (today once, against the policy current at
   the check), T8, T10.
   **Concurrent-sessions part done 2026-12-01 (`feat/0.3-concurrent-sessions`).** Rule: whatever a non-focused session
   touches while it runs is owned by the session; UI-only caches follow focus. AccountSessions: `SessionHub.open(_:focus:)`
   keeps the other sessions open, `focus(_:)` (detaches the binder, publishes the focus change, ends / suspends nothing),
   `end` moves focus to the next open, unlocked session in `focusPreference` order, per-account `locks` (`lock` suspends
   that session only), `route(from:attached:)` (focused model / background handler / dropped), `SessionSyncPlan.order`
   (T10), `StaggeredOpener`, `ItemPolicy.effective`, `VisibleAccounts`, `AccountNotificationPayload`, `AccountBadge`,
   new teardown trigger `.focus`. App: `AccountSession` owns its `CachedLabelPolicyEngine`, `LicenceRightsStore`,
   `MailNotifier`, mail engine + its adoption data, background loop; its engine reports through `deliverMail` →
   `route`. `AccountSessionsLive.swift`: `focusAccount` (= `releaseFocusedUI` → `sessions.focus` → `adoptFocus`),
   `openHeadless` (calendar store + engine first so the account's labels reach its own engine, then mail store + engine,
   one pass, notifier armed, background loop: Inbox delta / snooze / outbox / 5-min full incl. calendar),
   `openBackgroundSessions` (after the focused session's first pass, at launch and unlock), `endBackgroundSession`.
   `MailModel.startLive` adopts a running engine (no second store, no resync); `releaseForFocus` saves open drafts with
   the account's own engine, then drops only UI state. `AppModel.compliance` reads the focused session's engine.
   Enforcement: every open session is "active" (its lock / prompt applies to it), per-account debounce, the tick and
   wipe-group check iterate every session, `probeInactiveAccounts` skips open sessions, wiping a background account
   ends only it; the keyring locks only when no unlocked session remains. `trust.sessionLock` = the focused account's
   hub lock. `AccountsModel.focus` / `noteFocused`, `AccountRegistry.lastFocusedId` (optional, sealed; launch focus
   `lastFocusedId ?? default`). Keyed singletons: per session — label engine, `LicenceRightsStore`, `MailNotifier` (+
   `MailBadge` sum), mail loop, `sessionLock`; follow focus (cleared on every focus change, the session keeps
   nothing of them) — `PurviewPolicy` (settings, provider, composer states), `SearchBoxState`, protected body /
   attachment stores, inline image / preview / thumbnail stores (`ReaderExtras.dropAll`), `MessageWindows`, `ComposeHub`
   (binder). Per-item policy: every `trust.effectivePolicy` call site goes through `effectivePolicy(forAccount:)` (the
   bare property is deleted), with `ReaderState.accountId` / `ComposerState.accountId`. Window sharing: strictest
   across `VisibleAccounts.of(focused:, windows:)` (focused + standalone reader / composer windows' accounts).
   Deviations: (m) PurviewPolicy, SearchBoxState, the protected / inline / preview / thumbnail stores and
   MessageWindows follow focus instead of being keyed — only the focused account renders content in step 3 (step 4's
   mixed views key them by row account); (n) a focus change closes the unfocused account's standalone readers and
   saves + closes its open composers (drafts stay on its server); (o) a session-locked background account keeps its
   cache keys in memory while another session runs (dropping one account's keys would make `CacheKeyring` create
   fresh ones → resync); its stores, engines and rights are dropped; (p) background accounts notify without the
   "Needs you only" triage filter and VIP lookup (both live on the focused MailModel) and their sends finish silently;
   (q) the plan's §8 T8/T10 are in `CoreSelfTest/Accounts03ConcurrentTests.swift` (driving the real hub, opener,
   MailSync with stub services, `AccountWipeLayout` on a temp dir); the app-side wiring is compile-enforced + source
   checks; (r) CAE: `fix/0.3-cae-sync` is not a branch here — `cae-services` is merged; mail (status → the session's
   lifecycle, also in the background) and calendar (the session's episode in its engine) both join the per-session
   episode; (s) launch focus still comes from the `Auth.activeAccountId` UserDefaults mirror (the registry is sealed
   until unlock); `lastFocusedId` is written on every focus and used when the mirror is empty; (t) a focus change is
   refused (toast, nothing dropped) when an open draft can't be saved; `AppModel.driveSessions` starts every unfocused,
   unlocked session's background loop on each focus change (`SessionHub.driver`). Open: posture re-evaluated per
   tenant policy on open / focus; live verification with two accounts.
4. **All Inboxes + unified search:** `UnifiedInbox.page(accounts:)`, `AccountCursor`, `.allAccounts`,
   `UnifiedRows.mergePage/visible`, SearchBoxState keyed, reader resolves the session from the row, row account
   bar/dot. Tests T2, T4.
   **Done 2026-12-01 (`feat/0.3-all-inboxes`).** Rule: every row, action, reader and policy check resolves through the
   row's account (its session via `SessionHub.rowSession`, never focus). Core (MailCore `AllAccounts.swift`, tested):
   `UnifiedRowKey` (account, id; `token` for SwiftUI / `MailChrome.marked`), `AccountCursor` (whole-second received →
   account id → message id, all desc) with per-store cursors derived per account (same account → `(t, id)`, accounts
   already emitted at t → `(t, "")`, accounts not yet emitted → `(t+1 s, "")`), `UnifiedInbox.page(accounts:)` /
   `mergeTagged` (dedup per (account, id)), `UnifiedRows.mergePage / visible / purge / policies` (each row by its own
   account's label engine; no engine → that row fails closed), `CrossAccountBulk` (split per account in list order, one
   `BulkPlanner.plan` per account against its own store, apply / undo through each account's own `MailSync`; an
   account without an engine fails its part), `MailActionInverse` (the app's `TriageUndo.inverse` delegates),
   `UnifiedSearch.merge` (newest by (received, account, id); best match interleaves per-account rankings rank by rank,
   since scores of two indexes aren't comparable), `SearchBoxKey` (`SearchBoxState.key`). AccountSessions:
   `SessionHub.rowSession(_:)` (open, unlocked, not ended) and `availableForMixedViews`. App: `VirtualFolder.allAccounts`
   (`niivo-virtual:all-accounts`, title "All Inboxes"); `AllInboxes.swift` (`AllInboxesModel` + `AllInboxesListView` /
   `AllInboxesRow` / `AllInboxesReaderView`) swapped in for the message list and reader like the groups surface, in
   both skins; sidebar: with more than one account the "All Inboxes" smart item is the all-accounts one (it replaces the
   per-mailbox one, whose inboxes it includes; same show / hide setting); `MailModel.run` / search / reloadList /
   applySearchOrder / screenPolicy branch to it; one ⌘Z via `UndoEntry.crossAccount` on the mail undo stack; A4:
   TrustWiring's visible set adds the accounts All Inboxes lists; `AccountSession.suspend` (lock, session lock,
   sign-out, wipe and removal all pass through it) purges that account's rows, policies, marks, selection and reader from
   memory; a background session's mail event reloads the list; one account left → the Inbox opens. Tests: T2, T4 and the
   step-4 cases in `CoreSelfTest/Accounts04Tests.swift` (two real stores, two real `MailSync` engines, the real hub).
   Deviations: (u) All Inboxes rows — of every account, the focused one's too — don't go through `ReaderContent` /
   `MessageWindows` (their protected-body, inline-image, preview, AI and action paths read the focused account's stores
   — (m) is still in force): the All Inboxes reader shows header + sanitised body (no remote or inline images, no
   attachment previews, no mark-as-read on open) under the row's own policy and capture shield (label or the account's
   trust policy, per region; rows of an account that blocks capture are shielded per row); private-redacted, protected
   or unknown-label bodies show "Open in Its Account" instead of decrypting; keys: ↑ / ↓ / ↩ in the list, the rest via
   the Mail menu commands;
   (v) snooze / categorise from All Inboxes ask to open the message in its account (reply / reply all / forward work
   there since step 5, below); (w) paging and search are local-cache only (no server `loadOlder` / `$search`), no
   conversation grouping, no Ask / group hits; all-accounts searches aren't remembered in any account's store
   (suggestions still list the focused account's recents); (x) no `MailSearchScope.allAccounts` case: the all-accounts
   scope is implied by the All Inboxes selection (a new case in the persisted, `CaseIterable` scope would show in
   single-account pickers); (y) `AccountBadge` is the dock-count sum, so the row marker is a colour bar + `AccountDot`
   (AccountsViews); (z) the reader logic duplicates `MailModel.standaloneReader`'s fail-closed rules with the row's
   engine (no thread). Open: live verification with two accounts.
5. **From across accounts + forward gate:** Verdict as reason codes + arguments (localised in the app, no English in
   MailCore), `fromChoices(sessions:)`, ComposerState ids, grouped picker, block banner, confirm sheet, header chip.
   Tests T6, T7.
   **Done 2026-12-01 (`feat/0.3-from-picker`).** Rule: a draft is saved and sent through **its** account's session only
   (MailSync = store + Graph service, label engine, Purview stamp tenant); the original's checks (rights, protection,
   the gate) through the source account's session; neither falls back to focus. Core (MailCore, tested):
   `CrossAccountForward.evaluate` returns `.allow` / `.confirm(ForwardGateReason)` / `.block(ForwardGateReason)` —
   `ForwardGateCode` (encrypted, labelUnresolved, protectedLabel, sourceCopyOutBlocked, attachmentsBlocked,
   policyUnavailable, labelledLeavesTenant, leavesTenant) + args (account titles, label names); no English in MailCore,
   the app's `ForwardGateText` localises every code. Fail direction: an unsynced source tree, a `tenantUnknown`
   provenance or an unloaded policy blocks; A's / B's `ForwardPolicy` (copy-out, attachments) only tighten.
   `CrossAccountForward.gate` adds the confirm sheet for allowed cross-tenant content (`leavesTenant`) and
   `acceptanceKey` (source, sending, verdict: one acceptance per pair). `CrossAccountCompose.swift`: `FromChoices.build`
   (`FromChoice` keyed by (account, identity), one group per open account, own identities only, self-send first,
   signed-in fallback), `FromDefault.pick` (reply / forward → the source account: mailbox identity, addressed alias,
   primary; new → focused, or in All Inboxes the registry default), `FromSwitchPlan` (move, cross-account wire,
   label kept only within one tenant, otherwise removed + required unless the target publishes no labels; floor only
   within the original's tenant), `DraftMove.move` (fresh `DraftSession` saved in the new account, then the old draft
   deleted; a failed save deletes nothing), `CrossAccountDraft.wire` (cross-account reply / forward → a new message,
   never createReply of an id the sending mailbox doesn't have — T2's same-id hazard) and `.quote` (history quoted
   locally, header labels supplied localised by the app). App (`ComposeAccounts.swift`): `MailModel.composeRoute`
   (focused → this model, others → `SessionHub.rowSession`; nil → no save / send), `ComposerState.sourceAccountId` /
   `pendingFrom` / `needsNewLabel` / `crossAccount` / `stampTenant`; `chooseFrom` → same account in place, another
   account through the gate (block → banner, Send refused; warning → confirm sheet), the move runs in the composer's
   `serialSave` chain with the gate re-checked inside, history fetched and a forward's attachments copied through the
   source session; send re-checks the gate, needs a new label when one was removed, queues on the draft account's
   MailSync (undo reaches the same engine, `pendingSendSyncs`); grouped `ComposerFromMenu` (both header variants),
   `ComposerGateBanner`, `forwardGateSheet`, `ComposerAccountChip` ("Sending from …" with >1 account); All Inboxes
   reply / reply all / forward (keys, menu and reader buttons) open in the row's account with its From. A4: the
   visible set adds every open draft's account and its original's. Lock / sign-out / wipe / removal of an account
   closes its drafts (`dropComposers`, toast; the last autosave stays on its server). Tests: T6, T7 and the step-5
   cases in `CoreSelfTest/Accounts05Tests.swift` (two real MailSync engines with recording services: saved in B /
   deleted from A, failed move deletes nothing, send through B only; l10n + source checks); `AccountsTests` §6 moved
   to codes. Deviations: (aa) the gate also covers reopened drafts (their stored copy stands in for the original) and
   asks once for unlabelled cross-tenant content (`leavesTenant`), beyond A7's "allowed"; (ab) a blocked or unaccepted
   From stays *pending* — the draft keeps saving in its current account, nothing of it reaches the target; (ac) a
   draft of a non-focused account gets no Purview policy-SDK default / mandatory / justification (those settings are
   the focused tenant's), only its own tree's label gate; AI, OneDrive grants, voice learning and the Purview audit
   commit run only for focused drafts; its "Show original" isn't offered (the original reader path is the focused
   account's); also MailTips, ghost text and OneDrive attach are off for it; (ad) cross-account history is quoted locally from the source body (inline `cid:` images of the
   original don't carry over); turning "omit history" on after the move doesn't remove it; (ae) the forward's
   attachments are copied as files (item / reference attachments are skipped); (af) the send-time "Sending from …" undo
   toast of a background account comes from MailModel (its engine's events go to its background handler, deviation p);
   (ag) every gate decision (From change, the move, Send, the disabled Send button) goes through
   `CrossAccountForward.step`; the move is refused while a reopened draft's body is loading, and a reopened draft's
   server attachments are fetched through the old account and come along as files (refused if one can't be copied).
   Open: live verification with two real tenants (CLICK-THROUGH-0.3 §Accounts 4).
6. **Sidebar groups, Settings, delegate subsection, agent router, AIContextScope at every builder, ⌘⌥1…9.**
   Tests T5, T11.
   **Done 2026-12-01 (`feat/0.3-sidebar-accounts`).** Owner feedback: the stopgap switcher (niivo `SidebarAccountPicker`,
   classic `SidebarAccountsSwitcher`) was "bad" — both are deleted. Core (MailCore `SidebarAccounts.swift`, tested):
   `SidebarAccountGroups.layout` (one group per account in registry order with more than one account; All Inboxes on top
   only then and only with its show / hide setting; a group's state `open / opening / locked / signInNeeded / removed` —
   anything but open shows its state only, no folders, no count; rows keyed by (account, folder)), `inboxUnread` (the
   header count; MailNotifier's badge uses the same function, so headers add up to the dock badge), `openAfterFocus`,
   `SidebarCollapseState` (UserDefaults `sidebar.collapsedAccounts.v1`, account ids only, pruned on removal),
   `visibleAccounts` (A4), `AccountShortcuts` + its reserved-chord table, `AccountMailboxes` (delegate / shared rows);
   `AIRequestScope`; `MailNotificationText.render / withAccount` (T11). App (`SidebarAccountGroups.swift`):
   `SidebarAccountsModel` reads every non-focused account through `SessionHub.rowSession` (its own open, unlocked
   session) only; both sidebars render All Inboxes, then per account a header (colour dot, name, unread or state,
   disclosure; click = collapse; context menu Open This Account / Settings for This Account… / Collapse / Sign Out…)
   followed by — focused — the live blocks (Today, Favourites, Smart views, mailboxes, Groups) or — others — their folder
   favourites and top-level folders; a click focuses through `AccountsModel.focus` → `focusAccount` and opens the folder
   only if focus really moved (`openAfterFocus`). A4: expanded groups' accounts join TrustWiring's visible set; a
   suspended session refreshes its group at once. Settings → Accounts: each row expands (also from the sidebar's
   "Settings for This Account…") to a status line (open here / syncing in the background / not open / locked /
   sign-in needed / removed), its shortcut, its own tenant policy summary (profile, AI, capture, copy-out, cache window)
   and "Delegate and shared mailboxes" from its own settings. AI (A5): `AIContextInput(me:account:aiAllowed:)` —
   every part (open message, draft, agenda, people, related) is set with its owning account and filtered by
   `AIContextScope` (forgotten sites don't compile); `Backend.inProcess(accountId:)` is required; the in-app executor
   is `AccountToolRouter.bound(to:)` the request account; an All Inboxes selection of another / several accounts refuses
   the agent and Ask ("Select messages from one account" / "Open the message in its account to use AI"); requests
   started under one account drop their result (and further provider calls) once focus moved (`requestEpoch`). Tests:
   T5, T11 and the step-6 cases in `CoreSelfTest/Accounts06Tests.swift`. `ThemePreview --sidebar-only` renders the groups
   (niivo / classic, focused expanded or collapsed). Deviations: (ah) **shortcut ⌥⇧⌘1…9**, not ⌘⌥1…9: ⌥⌘1–4 are the
   calendar views, ⌃⌘1–7 sections / People / Tasks / Directory / When / Deep, ⌘1–8 Desk / day counts / Settings tabs,
   ⌃⌥ is VoiceOver's modifier pair, ⇧⌘3–5 / ⌃⇧⌘3–4 screenshots, ⌃⌥⌘8 invert colours; the test checks the chords against
   that table and a scan of every literal digit shortcut in the app; (ai) non-focused groups show folder favourites of
   their own mailbox and top-level folders only (no Today / smart views / trays / shared mailboxes / Groups — those need
   the UI models; the full tree shows once the account is focused); favourites are read, never written, from a
   non-focused store; (aj) "Sign Out…" in a group = Settings → Remove (this app's sign-out wipes the account's cache);
   (ak) **the router is bound to one account per request** (the focused one): the model can't reach a second account
   in the same conversation (A5 reading of "agent router"); a request from another account's content is refused
   rather than run in its session (the context pack, gate and assistant are the focused account's); (al) **delegate
   subsection cut down**: read-only list per account in Settings; Persona `.assistant` (principals' inboxes in All
   Inboxes, send-on-behalf From default) is not built; (am) `requestEpoch` guards triage, summary, Ask, bulk plan and the
   composer helper; other AI paths rely on the focus teardown (`ai.reset`, composers saved + closed, deviation n);
   (an) the arrow-key order of the niivo sidebar still walks the focused account's rows only; (ao) **AIContextScope is
   structural only at the context pack and the agent toolbox** (`AIContextInput` / `Backend.inProcess` require the
   account). Triage, summary, draft, Ask retrieval, bulk plan, meeting brief, Today and People AI read the focused
   account's store / reader / composer only (another account's reader and composers are closed on focus change,
   deviation n; All Inboxes rows never reach them, deviation u) plus `requestEpoch`; they don't take an `account:` yet;
   (ap) A4: every open non-focused group counts as visible, collapsed ones too (their unread count shows); (aq) the
   focused group keeps its live sidebar while it needs a sign-in (only lock hides it); a folder click waits up to 3 s for
   the adopted engine's folders, else focuses only; (ar) not built from §3: drag reorder (Move Up / Down stay) and a
   consent-needed status in the account row (the add flow shows the consent link); (as) ⌥⇧⌘digit is unverified on
   layouts where Shift changes the digit key (Swiss / French) — first item on the click list. Open: live verification
   with two accounts (CLICK-THROUGH-0.3 §Accounts).
7. **Docs:** ACCOUNTS.md §8 (phase 1b + deviation), BACKLOG §4, CLICK-THROUGH-0.3 "Accounts".
   **Done 2026-12-01** (`release/0.3-integration`, docs only). ACCOUNTS.md §8 describes phase 1b as built (concurrent
   sessions, All Inboxes, From + forward gate, sidebar groups, per-tenant signed policy with the strict default for
   tenants without a document, remote images on request in labelled unprotected mail) and lists every deviation above,
   keyed by step. BACKLOG §4: the multi-account rows are Done (UNVERIFIED by hand); each open follow-up has its own row
   (§4: background Needs-you / VIP, per-tenant posture, All Inboxes reader, non-focused drafts, Persona assistant,
   non-focused group trees, AIContextScope at every builder, drag reorder; §11: watermark → `screenPolicy`, relabel
   trigger, snoozed loops, "You promised a reply"). CLICK-THROUGH-0.3: "Accounts" (two accounts, then the second-tenant
   items numbered as §10, plus window capture as 11), People window and loops, remote images in labelled mail,
   multi-select delete. Only the self-tests have run; nothing is checked by hand.

## 8. Tests (Accounts03Tests.swift)
T1 label tenant without globals · T2 cross-account keyset paging incl. same id in two stores · T3 per-tenant policy
load, wrong-key rejection, per-tenant anti-rollback · T4 capture/copy-out most-restrictive, row shielding per account
(regression for "no strictest-wins") · T5 AIContextScope + router refusal · T6 forward gate reason codes (same tenant
allow, cross-tenant unlabelled allow, unprotected label → labelled, protected / unknown id / rpmsg / foreignProtected
→ block) · T7 From choices and reply default · T8 wipe isolation on a temp dir · T9 registry v2 decode + legacy
migration ids · T10 `SessionSyncPlan.order` · T11 `NotificationText.render(_:policy:)` · T12 l10n via L10n02.

## 9. l10n
~40 keys (group headers, Open, status, All accounts, one-account selection, From headers, the four gate messages with
positional `%1$@ %2$@`, Send anyway? / Don't send, policy summary rows, "Account %lld"; plurals "%lld accounts",
"%lld unread"). Swiss German, no ß.

## 10. Needs a second real tenant (→ CLICK-THROUGH-0.3 §Accounts)
1 add tenant B: consent / admin-consent URL, incremental consent · 2 tenant-scoped silent authority across restart,
shared cache without collisions · 3 label provenance live, foreignProtected, MIP with B's RMS · 4 forward gate end to
end with real B labels · 5 CAE: revoke B while A stays live; CP1 with both tenants' CA · 6 per-tenant signed policy
via B's MDM · 7 wipe-group check in B · 8 delegate mailbox of a B principal, send-on-behalf Sent placement · 9
throttling with two tenants · 10 B2B guest: distinct homeAccountId or not (decides `Account.id` uniqueness).
Same-tenant second account covers concurrency, isolation, merge, From grouping, same-tenant gate, router, and the
0.2 → 0.3 migration (copy the support folder, check mtimes, no full resync).
