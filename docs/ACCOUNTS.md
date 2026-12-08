# Accounts — multiple sign-ins, any tenant, other providers later

Status: phase 1 (Microsoft 365, any tenant) built, 2026-12-01: 1a on 2026-11-20, 1b (concurrent sessions) in 0.3; see §8. UNVERIFIED by hand with two accounts. Owner ask: "ability to add other accounts i.e.
other sign-ins to other tenants … initially M365 tenants, but would be good to support Gmail, Apple, Outlook.com,
IMAP/SMTP, JMAP etc."

## 1. Decisions (binding)

| # | Decision | Why |
|---|----------|-----|
| A1 | **Policies are per account** (owner decision, 2026-11-20). Each account's device-trust policy, AI access, screen capture, copy-out, offline storage, label rules and Purview settings apply only to that account's content. | Tenant A's admin governs tenant A's data, not tenant B's. A strictest-wins policy would let one tenant's policy switch off features on another tenant's content. |
| A2 | A window or pane that shows one account's content uses **that account's policy**. A reader or composer uses the policy of the account that owns the message or draft. | Follows from A1. |
| A3 | **Mixed surfaces** (All Inboxes, unified search, notifications, menu-bar count) apply each row's own account policy. If an account blocks capture, its rows are blanked or shielded **per row**, as with today's per-row redaction; other accounts' rows are unaffected. | Follows from A1. |
| A4 | A setting that exists **only at window level** (`NSWindow.sharingType`) takes the **most restrictive value across the accounts currently visible in that window**. This is the only place a cross-account "most restrictive" rule is used. | A window can hold only one value. Leaving the strict account's rows capturable would break that account's policy. |
| A5 | **AI**: each request uses only content its own account allows, under that account's AI policy and tier. Context is never mixed across accounts. Stories are per account. | Each tenant decides whether its content reaches a model. |
| A6 | App-wide settings that can't be per account (launch at login, menu-bar mode, theme, layout) aren't policies and stay global. | Not tenant data. |
| A7 | **Forwarding across accounts** (sending tenant A mail from tenant B's account): unlabelled content is allowed; content whose label has no protection is allowed after an explicit warning; encrypted content, or a label that can't be resolved, is blocked. Same-tenant accounts aren't "cross". Changing the From of a reply or forward to another tenant's identity goes through the same gate. | A label floor belongs to the tenant that applied it. Tenant B can't enforce tenant A's encryption. |
| A8 | Account #1 is the existing single account. Its id is its MSAL home-account identifier, **byte-identical** to the old `auth.accountKey`, so the same store files and keyring slots are reused. Nothing is resynced or deleted on update. | Zero data loss. A different string would make the keyring report `fresh`, which discards the cache. |
| A9 | No account falls back to a process-wide tenant. Its tenant is passed explicitly to each Graph service, which hands it to the label parser. Since 0.3 step 1 (2026-12-01) every parser takes a required `LabelScope` (`.tenant(id)` / `.none`), and `.none` reads a label as unknown, never unlabelled. Since step 2 (2026-12-01) the former `MIPMetadata.homeTenantId` static is deleted; the tenant lives on the account's session (`AccountSessionState`: label scope for the parsers, Purview tenant for the `msip_labels` SiteId stamp, nil once the session ends). | If B's labels were parsed against A's tenant, they would read as "foreign" and B's labelled mail would be treated as unlabelled (fails open). |
| A10 | Authority: Add Account always uses `organizations` with `prompt=select_account`. Silent tokens use `https://login.microsoftonline.com/<account tenant>`. | The registration (appId <your-client-id>) was switched to multi-tenant (`AzureADMultipleOrgs`) by the owner on 2026-11-20. Another tenant still has to consent (AADSTS65001/90094 show the admin-consent URL). The single-tenant errors (AADSTS50020/700016/50194) stay mapped for older cached configs. |

## 2. Account model

`CalendarCore/Accounts.swift` (UI-free, tested):

```
Account { id, provider, tenantId?, username, displayName, colour, addedAt }
  id        = MSAL homeAccountId.identifier ("<oid>.<tid>") for Microsoft 365; provider-specific for later providers
  storeKey  = AccountStoreNaming.safeName(id), the same function CacheKeyring.safeName uses
AccountRegistry { accounts (ordered), defaultAccountId }    // add / remove / move / recolour / default
```

- The registry is persisted **sealed** (`AESGCMCipher`) in `accounts.sealed` under a keyring slot that belongs to
  no single account (`"accounts-registry"`), so removing any account, including #1, keeps the registry readable.
- **Unreadable is not absent.** If the file exists but can't be opened (keyring locked, wrong key), migration
  doesn't run and the file isn't overwritten. The app keeps working as the legacy single account until it unlocks.
- **Migration** (`AccountMigration.plan`): no registry file plus a signed-in MSAL account means one `Account` with
  `id = homeAccountId` becomes the default. Nothing is copied, renamed or resynced.
- Store files per account (unchanged naming): `<safe id>.sqlite` (calendar), `<safe id>-mail.sqlite` (mail).
  Keyring slots: `<safe id>/<purpose>`. Removing an account deletes both files and its slots, then calls
  `MSAL remove(account)`.

## 3. Provider abstraction

`AccountProvider`: `.microsoft365` (phase 1), with `.outlookCom`, `.gmail`, `.icloud`, `.imap`, `.jmap` declared
for later phases. They're not selectable in the UI.

`ProviderCapabilities` (OptionSet) describes what a provider can do: `mail`, `calendar`, `contacts`, `tasks`,
`sensitivityLabels`, `rightsManagement`, `sharedMailboxes`, `serverSearch`, `push`, `categories`, `serverRules`,
`sendAs`. Surfaces check capabilities, never the provider. For example, the label picker appears only when
`sensitivityLabels` is set, and the shared-mailbox menu only when `sharedMailboxes` is set.

Service protocols. Graph is the first implementation of each. The app already uses `CalendarService` (CalendarCore)
and `MailService` (MailCore); phase 2 adds a provider factory:

```
protocol AccountServices {          // one per signed-in account
  var account: Account { get }
  var capabilities: ProviderCapabilities { get }
  func mail() -> MailService?       // nil if the provider has no mail
  func calendar() -> CalendarService?
  func contacts() -> ContactsService?   // phase 2
}
```

| Provider | Mail | Calendar | Contacts | Labels/RMS | Notes |
|---|---|---|---|---|---|
| Microsoft 365 (Graph) | Graph | Graph | Graph | yes (MIP) | phase 1 |
| Outlook.com (MSA) | Graph (consumers) | Graph | Graph | no | needs `AzureADandPersonalMicrosoftAccount` audience |
| Gmail | Gmail API (or IMAP + XOAUTH2) | Google Calendar API | People API | no | OAuth app verification + restricted-scope security assessment for `gmail.modify` |
| iCloud | IMAP/SMTP (app-specific password) | CalDAV | CardDAV | no | no OAuth; app-specific password in the keychain |
| IMAP/SMTP | IMAP4rev1 + IDLE, SMTP AUTH (PLAIN/XOAUTH2) | none (CalDAV optional) | none (CardDAV optional) | no | UID/MODSEQ (CONDSTORE/QRESYNC) sync |
| JMAP (Fastmail, etc.) | JMAP Mail + EventSource push | JMAP Calendars | JMAP Contacts | no | session URL discovery |

## 4. Subsystems, per account

| Subsystem | Today (single) | Phase 1 |
|---|---|---|
| Auth (MSAL) | one `Auth`, `allAccounts().first` | one `Auth` per account, sharing a single MSAL application/cache; account looked up **by identifier**; silent authority `/<tenantId>`; CAE (CP1) and claims challenges per account; sign-out per account |
| Store + keyring | keyed by `accountKey` | unchanged keys (A8); one file pair and one slot pair per account |
| Label tenant | static `MIPMetadata.homeTenantId` | required `labelScope:` on each `GraphMailService` / `GraphCalendarService` / `GraphGroupsService` and every label parser (0.3 step 1); the static is deleted and the tenant lives on the account session, which also gives the Purview stamp tenant (A9, 0.3 step 2) |
| Label tree, policy engine | one `CachedLabelPolicyEngine` | one per account, synced from that tenant |
| MIP bridge / RMS | one coordinator | one context per account, built with that account's UPN and its RMS token (`aadrm.com`, authority = account tenant) |
| Trust policy | one effective policy | `AccountPolicies`: account id → `TrustPolicy`; `policy(for:)`, `rowShielded`, `windowSharing(visible:)` (A1–A4) |
| AI gate / Stories / semantic index | one | per account (A5): `AIContextScope.filter` drops other accounts' items before a request is built |
| Search | one index per store | one index per account (it lives in the store); unified search queries each and passes every row through its own account's policy |
| Notifier, menu-bar count | one | each item carries its account id; shielding per item (A3) |
| PeopleHub | one | per account, so directories don't mix |
| OfficeMCP / agent tools | one backend | `AccountScope`: the tool argument `account` (id, UPN or `"default"`); results tagged with `account`; no single result spans accounts |
| Shared/delegated mailboxes | `"me"` / address strings inside the one account | unchanged, now nested under their owning account |

## 5. Auth errors

`AccountAuthError.classify(errorText, tenant, clientId)` (pure, tested):

| AADSTS | Meaning | Shown |
|---|---|---|
| 50020, 700016, 50194 | app not enabled for that organisation (single-tenant registration) | "This app isn't enabled for other organisations yet." |
| 65001, 90094, 90095 | admin consent required | "An administrator of this organisation needs to approve niivo mail." + `https://login.microsoftonline.com/<tenant>/adminconsent?client_id=<appId>` (copy / open) |
| anything else | as today | MSAL's message |

We don't work around these errors. No retry loops, and no fallback to another tenant.

## 6. UI (phase 1)

- **Settings → Accounts**: list (colour dot, name, UPN, tenant, default badge), Add Account (browser PKCE with
  `prompt=select_account`), Remove (confirm; wipes that account's stores, keyring slots and MSAL account), move
  up/down, colour, make default.
- **Sidebar**: when there's more than one account, accounts appear as top-level groups with a colour dot. Each
  group holds its own folders and shared mailboxes.
- **Composer From**: identities from all accounts, labelled with the account. A reply defaults to the account that
  received the message. Changing to another tenant's identity runs the forward gate (A7).
- **All Inboxes**: spans accounts; each row shows the account colour and is shielded under its own account's policy.

## 7. Phase 2/3 — listed, not built

- Gmail: Google OAuth client (loopback/PKCE), app verification, CASA security assessment for restricted scopes,
  Gmail API history-id sync, labels mapped to folders, Google Calendar + People API.
- Outlook.com: change the audience to `AzureADandPersonalMicrosoftAccount` (`consumers` tenant); no MIP.
- IMAP/SMTP: IMAP4rev1, IDLE (one connection per watched folder), CONDSTORE/QRESYNC, SMTP AUTH with STARTTLS/
  implicit TLS, XOAUTH2 for providers that support it, and per-account password storage in the keychain.
- iCloud: IMAP/SMTP + CalDAV/CardDAV with app-specific passwords.
- JMAP: session discovery, `Email/changes`, EventSource / WebPush push, JMAP Calendars.
- Cross-provider: a mail-model adapter so Gmail labels and IMAP keywords map to folders and categories, and a
  "no labels" capability so compliance features hide cleanly.

## 8. Build status (2026-12-01)

**Phase 1b is built** (docs/MULTI-ACCOUNT-PLAN.md §7 steps 1–6, branch `release/0.3-integration`). Self-tests only:
`CoreSelfTest` `Accounts03Tests`, `Accounts03ConcurrentTests`, `TenantPolicyTests`, `Accounts04Tests`, `Accounts05Tests`,
`Accounts06Tests` (plan §8 T1–T8, T10, T11; T9 and T12 have no test tagged with that name). **Nothing here is verified by hand with two real accounts yet** (docs/CLICK-THROUGH-0.3.md
§Accounts).

**Architecture (deviation from the 1a plan, "a `MailModel` and `SyncEngine` per account"):** not a `MailModel` and `SyncEngine` per account. Each
signed-in account has a headless `AccountSession` (its Auth, Graph services with an explicit `LabelScope`, mail store +
`MailSync`, calendar store + engine, own `CachedLabelPolicyEngine`, `LicenceRightsStore`, `MailNotifier`, CAE claims
episode, per-account lock and background loop); `SessionHub` holds them. One **focused** account drives MailModel /
AppModel and the calendar; a focus change rebinds those UI models without ending or resyncing the others. Rule: what an
unfocused session uses while it runs is owned by the session; UI-only caches (`PurviewPolicy`, `SearchBoxState`,
protected body / attachment stores, inline image / preview / thumbnail stores, `MessageWindows`, `ComposeHub`) follow
focus and are cleared on every focus change. Session-bound hubs (People, To Do, presence, OneDrive, compose, Find a
time, group files, search folders, Groups, directory) read their service through `SessionBinder`, bound only once the
focused session is live. Calendar follows the focused account (no merged calendar).

**What runs:**
- **Concurrent sessions.** Every signed-in, unlocked account stays open and syncs in the background (Inbox delta,
  snooze wake, outbox, a 5-min full pass incl. calendar and labels). After unlock the focused session opens first, the
  others one by one after its first pass (`SessionSyncPlan.order`, `StaggeredOpener`). Focus: sidebar group, View →
  Account, Settings, ⌥⇧⌘1…9; persisted as `lastFocusedId` in the sealed registry. Locks, sign-in-again state, CAE
  and wipe are per account; the app lock (Touch ID / idle) stays global, set to the strictest across the device load
  and every loaded tenant (a tenant that turns it on locks the app once; 0.3 security review). Notifications carry their account (subtitle,
  payload) and the dock count is the sum.
- **All Inboxes** (sidebar, more than one account, both skins): rows of every open, unlocked account keyed by
  (account, id), keyset-paged across the local stores (`UnifiedInbox.page(accounts:)`, `AccountCursor`), each with its
  account's colour bar and its own label engine / trust policy (A3; a row without an engine fails closed). Archive /
  delete / read / flag split per account onto each account's own engine, one ⌘Z (`CrossAccountBulk`). The search box
  searches every account's own index while All Inboxes is shown (`UnifiedSearch.merge`). A locked, signed-out, wiped or
  removed account's rows leave the list and memory.
- **From across accounts + forward gate (A7).** The From picker groups every open account's own identities; reply /
  forward default to the receiving account (`FromDefault.pick`). A draft is saved and sent through its own account's
  session only (store, Graph, label engine, Purview stamp tenant). Changing From to another account moves the draft
  (saved there first, then deleted in the old account; a failed save deletes nothing) and runs
  `CrossAccountForward.evaluate`: encrypted, rights-protected, unresolvable-label content, an unsynced source tree or an
  unloaded policy **blocks** (banner, Send disabled); labelled or other cross-tenant content needs one confirmation per
  draft and account pair; attachments get the same verdict. A label that isn't valid in the new tenant is removed and a
  new one is required. Cross-account reply / forward becomes a new message with history quoted locally (never
  `createReply` of an id the sending mailbox doesn't have). "Sending from …" chip with more than one account.
- **Sidebar groups** (both skins; the stopgap switchers are deleted): All Inboxes on top, then one collapsible group per
  account (colour dot, name, unread count or state). The focused group shows the full live sidebar; other groups show
  their folder favourites and top-level folders, and a click focuses the account, then opens the folder. Locked /
  sign-in needed / removed groups show their state only. Collapse is persisted per account. Context menu: Open This
  Account, Settings for This Account…, Collapse, Sign Out… Settings → Accounts rows expand to status, shortcut, their
  own tenant policy summary and the account's delegate / shared mailboxes.
- **Per-tenant signed policy** (owner decision 2026-12-01). One signed document per tenant, same format as the single
  device document, keyed by tenant id: managed prefs `tenantPolicyDocuments` = { "<tid>": { "document", "signature" } }
  or the file pair `trust-policy.<tid>.json` + `.sig` next to config.json. Keys only from a **forced**
  `tenantPolicyPinnedKeysByTenant` = { "<tid>": ["keyId:base64"] }; a keyed document must name its tenant
  (`wrongTenant` otherwise); anti-rollback per tenant (`trust.policy.maxVersion.<tid>`). The **home tenant** (forced
  `tenantPolicyTenantId` if an account has that tenant, else the persisted one, else the earliest-added account's)
  keeps the legacy single document and its counter: no migration; a missing or rejected keyed home document leaves the
  legacy document in force. **Any other tenant without its own document gets the shipped strict default
  (`TrustPolicy.byodDefault`)**, including the BYOD offline grace of **3 days** and offline wipe at **14 days**; the
  device's forced MDM keys only tighten it. A rejected document falls back to the defaults, never to something looser.
  **Device-document floor (0.3 security review):** unless MDM forces `tenantPolicyTenantId` and that tenant is home,
  such a tenant also gets the device document, tighten-only and with its own wipe group (origin `…+device`), because
  the home pointer is otherwise a user-writable record or the first account added.
  Every per-item check goes through `trust.effectivePolicy(forAccount:)` (the bare property is deleted); the focused
  account's policy drives the rest of the UI. Window capture and window-level copy-out are the strictest across the
  visible accounts (A4: focused account, standalone reader / composer windows, All Inboxes accounts, open drafts and
  their originals, expanded or collapsed sidebar groups).
- **AI (A5).** The context pack (`AIContextInput(me:account:aiAllowed:)`) and the in-app agent
  (`Backend.inProcess(accountId:)`, `AccountToolRouter.bound(to:)`) are bound to one account per request; an All Inboxes
  selection from another / several accounts refuses the agent and Ask. Requests started under one account drop late
  results after a focus change (`requestEpoch`).
- **Remote images on request in labelled, unprotected mail** (owner decision 2026-12-01, `RemoteImageRule`,
  MailPolicy.swift): Load Remote Images and Always From This Sender work for a known label without protection in the
  account's own reader and conversation cards. Still blocked: encrypted / rights-protected bodies (label protection,
  IRM item licence), unknown labels, redacted (private) items, the group reader, the protected viewer and the All
  Inboxes reader. Nothing auto-loads. TrustPolicy has no remote-content control.

**Deviations from the plan** (letters as in MULTI-ACCOUNT-PLAN §7; steps 1, 2 and the step 3 policy part reuse (a)…):
- *Step 1 (label tenant):* (a) the global label tenant stayed write-only — superseded, deleted in step 2;
  (b) `MIPMetadata.tenant(forAccount:)` replaced by `LabelScope(account:)` with no fallback; (c) extra sites (batch
  parsers, `EMLReader`, `MailboxManager` groups service, DEV token path `.none`, `LiveWriteProbe` from the token);
  (d) Purview stamp SiteId from `PurviewPolicy.shared.accountTenant` — superseded in step 2 (session read-through);
  (e) MailModel's label-parse cache reset is gated on its own `labelScope`; (f) OfficeMCP scope from the token file.
- *Step 2 (AccountSession):* (a) the testable part is its own SwiftPM target `AccountSessions`; app bindings are
  compile-enforced + source checks; (b) AppModel / MailModel stay the focused account's UI models; (c) a lock suspends
  the session, sign-out / wipe / switch end it; the session opens before the launch probe; (d) behaviour change: A's
  sign-in error no longer shows for B; (e) `Auth.mailToken` reports through `onSession`; (f) non-session Auths
  (sign-in screen, probes, re-add check, OfficeMCP, LiveWriteProbe, DEV) use an unwired claims episode, so a challenge
  there stays an error; (g) PeopleHub reconfigured per session — superseded by (j); (h) `AppModel.enforce` acts on
  `SessionEffect.of`; (i) `dropSessionContent` runs the `SessionTeardown` steps; (j) `SessionBinder`: hubs keep no
  stored service, bound only to the focused, live session; (k) `MailModel.session` strong and observed, re-checked
  after every await; (l) account-keyed caches owner-keyed or cleared on every focus change; behaviour change: a lock
  also empties People, To Do, presence and compose state.
- *Step 3, per-tenant policy:* (a) a missing / rejected keyed home document falls back to the legacy document;
  (b) per-row consumers read the focused policy — superseded, every site now uses `effectivePolicy(forAccount:)`;
  (c) config.json's tenant isn't used for home resolution.
- *Step 3, concurrent sessions:* (m) `PurviewPolicy`, `SearchBoxState`, protected / inline / preview / thumbnail stores
  and `MessageWindows` follow focus instead of being keyed; (n) a focus change closes the unfocused account's
  standalone readers and saves + closes its composers; (o) a session-locked background account keeps its cache keys in
  memory while another session runs (its stores, engines and rights are dropped); (p) background accounts notify
  without the "Needs you only" filter and VIP lookup, and their sends finish silently; (q) T8 / T10 in
  `Accounts03ConcurrentTests.swift`; (r) CAE: `cae-services` merged, mail and calendar join the per-session episode;
  (s) launch focus still comes from the `Auth.activeAccountId` mirror (registry sealed until unlock), `lastFocusedId`
  when the mirror is empty; (t) a focus change is refused (toast) when an open draft can't be saved; background loops
  restart on each focus change. Open: posture is not re-evaluated per tenant policy on open / focus.
- *Step 4, All Inboxes:* (u) All Inboxes rows don't use `ReaderContent` / `MessageWindows`: its reader shows header +
  sanitised body (no remote or inline images, no attachment previews, no mark-as-read on open) under the row's own
  policy and shield; private, protected or unknown-label bodies show "Open in Its Account"; (v) snooze / categorise ask
  to open the message in its account (reply / reply all / forward work since step 5); (w) local cache only: no server
  paging or `$search`, no conversation grouping, no Ask / group hits, all-accounts searches aren't remembered;
  (x) no `MailSearchScope.allAccounts` case (implied by the All Inboxes selection); (y) row marker is a colour bar +
  `AccountDot`; (z) the reader duplicates `standaloneReader`'s fail-closed rules with the row's engine.
- *Step 5, From + gate:* (aa) the gate also covers reopened drafts and asks once for unlabelled cross-tenant content;
  (ab) a blocked or unaccepted From stays pending, the draft keeps saving in its current account; (ac) a non-focused
  account's draft gets no Purview SDK default / mandatory / justification, AI, OneDrive grants or attach, voice
  learning, Purview audit commit, MailTips, ghost text or "Show original"; (ad) history quoted locally (no `cid:`
  images; "omit history" after the move doesn't remove it); (ae) forwarded attachments copied as files (item /
  reference attachments skipped); (af) a background account's send undo toast comes from MailModel; (ag) every gate
  decision goes through `CrossAccountForward.step`; the move waits for a loading reopened draft and carries its server
  attachments as files.
- *Step 6, sidebar / Settings / AI:* (ah) shortcut **⌥⇧⌘1…9**, not ⌘⌥1…9 (⌥⌘1–4 are calendar views; checked against a
  reserved-chord table); (ai) non-focused groups show favourites and top-level folders only (no Today, smart views,
  trays, shared mailboxes or Groups); favourites are never written from a non-focused store; (aj) "Sign Out…" in a group
  = Settings → Remove (wipes the cache); (ak) the agent router is bound to one account per request, never a second one
  in the same conversation; (al) delegate subsection is a read-only list; Persona `.assistant` is not built; (am)
  `requestEpoch` guards triage, summary, Ask, bulk plan and the composer helper only; (an) the niivo sidebar's
  arrow keys walk the focused account's rows only; (ao) `AIContextScope` is structural only at the context pack and
  agent toolbox — triage, summary, draft, Ask retrieval, bulk, meeting brief, Today and People AI don't take an
  `account:`; (ap) every open non-focused group counts as visible for A4, collapsed ones too; (aq) the focused group
  keeps its live sidebar while it needs a sign-in; a folder click waits up to 3 s for the adopted folders;
  (ar) not built: drag reorder (Move Up / Down stay) and a consent-needed status in the account row; (as) ⌥⇧⌘digit is
  unverified on layouts where Shift changes the digit key (Swiss / French).

**Not built in phase 1b** (each is a row in BACKLOG §4 / §11): per-tenant posture re-evaluation, the All Inboxes reader
gaps (u)–(w), non-focused drafts (ac), Persona assistant (al), full trees in non-focused groups (ai), AIContextScope at
every builder (ao), drag reorder (ar), Needs-you / VIP for background accounts (p).

**History — phase 1a (2026-11-20).** One live session at a time: switching closed the session as a lock does, the
sidebar was an account switcher, and the app opened the last-open account. Core types from then
(`CalendarCore/Accounts.swift`, `TrustCore/AccountPolicies.swift`, `MailCore/CrossAccount.swift`,
`OfficeTools/AccountScope.swift`, `AccountsTests.swift`) are what phase 1b wires. Still true from 1a: "Default" decides
New Message From in All Inboxes and where the app goes after a removal; `config.json` shared and delegated mailboxes
belong to the configured tenant's account; a silent token for account #1 uses the application's own authority, other
accounts `https://login.microsoftonline.com/<tenant>`.
