# Hand click-through for 0.3 (2026-11-30)

Self-tests can't clear an UNVERIFIED tag; only someone using the app can. Use the signed 0.2.0+ build, signed in to your
own mailbox. Anything that sends or moves mail: only to yourself or a test folder. Tick a box, and when a row in
`BACKLOG.md` is fully ticked, drop its UNVERIFIED wording. Note anything broken next to the box.

Tenant-behaviour items (Graph shapes, MailTips fields, delta, invite `$select`…) are covered by the read-only
`MailReadProbe`, not this list.

## 1. First run (about 10 min, fresh user account or after Settings → Reset)
- [ ] Sign-in screen appears (no demo data), consent text, error state when cancelled
- [ ] Onboarding: all steps, AI choice, signatures, mailboxes, offline window, notifications
- [ ] Tenant config shipped: no `config.json` needed
- [ ] Settings opens as a sheet that fits a small window (resize the window very small)
- [ ] Auto-update: Check for Updates… reports "up to date" on 0.2.0 (and offers 0.3.0 once published)

## 2. Reading (15 min)
- [ ] Conversation view: card heights right, scroll wheel hands off from a card body to the stack, Expand/Collapse all
- [ ] Reader in dark mode (system dark, and the "show original" toggle)
- [ ] Inline attachment previews; attachment thumbnails in the list (turn on in Settings)
- [ ] Print a message; check the watermark repeats on every page of a long labelled mail (print to PDF)
- [ ] Export as .eml and as PDF (single and multi-select); open an .eml from Finder and by drop
- [ ] Read receipt bar on an incoming request (Always ask / Never / Always send)
- [ ] Gmail-quality search box: dropdown sits above the list, ↑↓ ↩ Esc work, Return opens the hit

## 3. Organising (15 min)
- [ ] Pin to top, private note, Reply Later / Set Aside trays
- [ ] Screener (turn on), Feed / Paper Trail views, Bundles
- [ ] Search folders: create, edit, delete; they appear in Outlook too
- [ ] Run rules now on a folder: dry run first, then run, then ⌘Z
- [ ] Favourites, categories (create, colour, assign, filter), smart views incl. Mentions
- [ ] Customise Toolbar… in both skins; Outlook keymap (⌘R / ⇧⌘R / ⌘J / ⇧⌘V)

## 4. Composing (20 min, to yourself)
- [ ] To/Cc/Bcc autocomplete: ↑↓ ↩ Tab Esc, ⌫ removes a token, paste many addresses, drag tokens between fields
- [ ] Expand a group (confirm above 25)
- [ ] @mention popup, emoji picker (check for a duplicate Edit-menu item), RTL toggle
- [ ] Image Size small / medium / actual; GPS stripped (check the received file's EXIF)
- [ ] Pop-out composer: start a second draft while one is open; both autosave; closing saves
- [ ] Reply above quoted history; reopen the draft; history still collapsed and intact
- [ ] AI draft opens in the editor, is editable, regenerates; inline AI edits (rewrite / shorten / tone / translate)
- [ ] Ghost text (turn on, on-device only)
- [ ] Signatures + templates export / import round trip
- [ ] Large attachment (≥ 20 MB) with progress; OneDrive link instead of a copy

## 5. Calendar (10 min)
- [ ] Birthdays and a holiday calendar overlay; working-hours shading
- [ ] ICS export of an event; "Add to Calendar…" on an .ics attachment
- [ ] Respond to an invite from a delegated calendar (if you have one)

## 6. Platform (10 min)
- [ ] Notifications: sound per folder / VIP, Focus respected, actions archive / mark read / reply
- [ ] Launch at login, menu-bar mode when the window closes
- [ ] Default mail app: a mailto: link opens niivo
- [ ] Diagnostics log: Reveal / Copy in Settings, no content in it
- [ ] VoiceOver on rows, actions and the reader; full keyboard navigation sidebar ↔ list ↔ reader ↔ composer
- [ ] Increase Contrast; DE / FR / IT UI (switch the system language, look for English left-overs)

## Context panel (10 min)
- [ ] niivo, pane right: third column beside the reader; drag its handle (240–380 pt); pane bottom: panel right of the reader; pane off: none
- [ ] Classic theme: trailing column beside the reader (HStack fallback, not `.inspector`); toolbar toggle; composer sheet ≥ 860 pt gets the column
- [ ] View ▸ Show / Hide Context Panel ⌥⌘I, the reader capsule button, Settings → Layout toggle; quit and relaunch keeps the setting
- [ ] Fast J/K through 20 mails: no flicker, no beachball; Related strip in the reader hides while the panel lists Related
- [ ] A related member with a watermark / capture-protected label: row shows "Protected message" + date only, screenshot shows the panel shielded
- [ ] Private, Highly Confidential, unknown-label and delegated-private seeds: locked / "aren't worked out" notes, no sender or subject leaks
- [ ] Composer: inline reply shows related(original) + recipient people; new mail shows recent conversations with the first To person; pop-out composer shows only the "main window only" hint
- [ ] Done on a promise from the panel closes it everywhere; clicking a promise / file opens its source message
- [ ] Narrow window (reader < 520 pt): 28 pt rail, click expands the panel as an overlay
- [ ] Settings export with the panel off, import on a Mac with it on (and an old export without the field)
- [ ] DE / FR / IT at 240 pt: no clipped section titles; perf on a real mailbox (`[Context] … ms=` and `context.build` in the log)

## Accounts (about 45 min, two accounts)
Sign in to two accounts (A = your own, B = a second one). The first two blocks need only a second account (same tenant
is enough); the numbered items need an account in another tenant and follow MULTI-ACCOUNT-PLAN §10 (11 is extra).
Only self-tests have run on any of this.

**Before anything else**
- [ ] ⌥⇧⌘1 / ⌥⇧⌘2 focus account 1 / 2 on a Swiss German and a French keyboard layout (Shift changes the digit key there); View → Account lists both with the shortcut

**Two accounts, one tenant**
- [ ] Add Account (Settings → Accounts): browser with the account picker; B appears in Settings, in the sidebar and opens in the background without taking focus
- [ ] Sidebar, both skins: All Inboxes on top, then one group per account (colour dot, name, unread); the focused group shows Today / Favourites / smart views / mailboxes / Groups, the other its favourites and top-level folders
- [ ] Click a folder in B's group: B takes focus, then that folder opens (no second click); click a group header: it collapses; quit and relaunch: collapse state and the focused account are kept
- [ ] Group context menu: Open This Account, Settings for This Account… (opens Settings with B's row expanded), Collapse, Sign Out… (= Remove, asks first)
- [ ] Settings → Accounts: each row expands to status (open here / syncing in the background / locked / sign-in needed), shortcut, policy summary, delegate and shared mailboxes; Move Up / Down changes the sidebar order; colour change shows everywhere
- [ ] Focus change keeps the other account syncing: send yourself a mail to B while A is focused; it arrives in B's group count, the dock badge (sum of both) and a notification with B's name as subtitle
- [ ] Focus change with an open draft in A: the draft is saved and closed, and is in A's Drafts on the server; A's standalone reader windows close
- [ ] All Inboxes: rows of both accounts, newest first, each with its colour bar; scroll far enough to page; ↑ / ↓ / ↩ work in the list
- [ ] All Inboxes: select rows of both accounts, archive, then ⌘Z once: both come back; delete / mark read / flag on a mixed selection
- [ ] All Inboxes reader: plain body without remote or inline images; a private / protected / unknown-label mail shows "Open in Its Account"; snooze / categorise ask to open the message in its account
- [ ] All Inboxes search: hits from both accounts, each opens its own account's message
- [ ] Reply / Reply All / Forward from an All Inboxes row of B: From is B's address; "Sending from …" chip; the mail leaves from B and its Sent copy is in B
- [ ] Composer From picker: grouped by account; switch a new draft from A to B: it disappears from A's Drafts and appears in B's
- [ ] Lock (or idle lock) and unlock: the focused account opens first, the other one after it; both groups show their folders again
- [ ] AI (if on): select rows of both accounts in All Inboxes and start the agent or Ask: refused with "Select messages from one account"; start a summary, switch focus before it finishes: no result lands in the other account
- [ ] Remove B: its group, rows and drafts go; A keeps running; B's store files are gone

**Second tenant** (needs an account in another tenant)
- [ ] 1 Add tenant B: consent, or the admin-consent link when B's admin hasn't consented
- [ ] 2 Quit and relaunch: B signs in silently (its own tenant authority), A too
- [ ] 3 B's labelled mail shows B's labels (not "foreign" / unlabelled); B's protected mail decrypts with B's rights
- [ ] 4 Forward gate: forward B's unlabelled mail from A → confirm sheet once; B's mail with an unprotected label → warning; B's encrypted mail → banner, Send disabled; a label not valid in A is removed and a new one required
- [ ] 5 Revoke B's sessions in Entra: B shows "Sign in again", A keeps working
- [ ] 6 Per-tenant signed policy delivered for B (managed prefs `tenantPolicyDocuments` or `trust-policy.<tid>.json` + `.sig`): Settings shows B's own policy; without it, B shows the strict default (3-day offline grace, wipe at 14 days)
- [ ] 7 Wipe-group check for B
- [ ] 8 Delegate mailbox of a B principal; send on behalf; Sent copy placement
- [ ] 9 Throttling with both tenants syncing
- [ ] 10 B2B guest account of A's tenant in B: is its account id distinct?
- [ ] 11 Window capture: show a capture-blocked account's mail next to the other account's (All Inboxes, or a reader window): a screenshot shows the window shielded

## People window and loops (10 min)
- [ ] People, Person, Tasks, Loop, Search windows come to the front when opened, also when already open behind the main window
- [ ] People page: traffic lights don't overlap the directory column; chips and loop rows wrap in a narrow window and in DE / FR / IT
- [ ] Loop rows: Accept suggestion, Dismiss (doesn't come back after reload), Mark done, Snooze… then Wake now, Open this loop, Open the message
- [ ] A snoozed loop sorts last and isn't counted in "Loops · N open"
- [ ] Suggested loops show a title and a why line; a loop whose mail is all protected / private shows a neutral title, no subject
- [ ] Context panel: clicking a person or a "Waiting on you / them" line opens their People page; related and file rows open the message

## Remote images in labelled mail (5 min)
- [ ] Labelled, unprotected mail: Load Remote Images loads them; Always From This Sender works; nothing loads before you ask
- [ ] Encrypted / protected, unknown-label and private (delegated) mail: the bar says why images stay blocked (toast), nothing loads
- [ ] Conversation cards follow the same rule

## Multi-select delete (5 min)
- [ ] ⌘-click and ⇧-click several rows, press ⌫ (and fn-⌫): all selected rows are deleted, one toast, one ⌘Z brings them all back
- [ ] Same via the Mail menu and the conversation header for delete / archive / flag / mark read
- [ ] A single selected row with stale marks: only that row is acted on

## Needs a second person or a special set-up
- Message recall (beta, off by default): recall a mail sent to a colleague
- Protected (MIP) mail and its attachments; protected meeting invites; label applied on send shows in Outlook
- Remote wipe / revocation / offline grace; CAE revocation with CP1 on (0.3)
- Group writes, room booking (needs Places), Find a time
