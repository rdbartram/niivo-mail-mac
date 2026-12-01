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
   **Concurrent-sessions part — IN PROGRESS (`feat/0.3-concurrent-sessions`).** Design rule: anything a non-focused
   session touches while it runs is owned by the session (label engine, `LicenceRightsStore`, protected-content
   coordinator, mail notifier, mail timer loop, calendar store/engine for its label tree); UI-only caches follow focus
   (cleared on every focus change). Checkpoints: (1) pure hub: `open` keeps others, `focus(_:)`, deterministic next
   focus, per-account lock, `SessionSyncPlan.order`, staggered opener, focused/background event router · (2) focus ≠
   lock (UI-only release, `AppModel.auth` follows focus) · (3) headless open of non-focused sessions · (4) enforcement
   per session · (5) ending a non-focused session keeps the others live · (6) app lock suspends all, unlock staggered ·
   (7) notifier per account · (8) `effectivePolicy(forAccount:)` sweep · (9) visible-set window sharing,
   `lastFocusedId`, l10n, docs.
4. **All Inboxes + unified search:** `UnifiedInbox.page(accounts:)`, `AccountCursor`, `.allAccounts`,
   `UnifiedRows.mergePage/visible`, SearchBoxState keyed, reader resolves the session from the row, row account
   bar/dot. Tests T2, T4.
5. **From across accounts + forward gate:** Verdict as reason codes + arguments (localised in the app, no English in
   MailCore), `fromChoices(sessions:)`, ComposerState ids, grouped picker, block banner, confirm sheet, header chip.
   Tests T6, T7.
6. **Sidebar groups, Settings, delegate subsection, agent router, AIContextScope at every builder, ⌘⌥1…9.**
   Tests T5, T11.
7. **Docs:** ACCOUNTS.md §8 (phase 1b + deviation), BACKLOG §4, CLICK-THROUGH-0.3 "Accounts".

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
