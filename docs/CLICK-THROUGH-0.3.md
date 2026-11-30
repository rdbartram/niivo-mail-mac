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

## Needs a second person or a special set-up
- Message recall (beta, off by default): recall a mail sent to a colleague
- Protected (MIP) mail and its attachments; protected meeting invites; label applied on send shows in Outlook
- Remote wipe / revocation / offline grace; CAE revocation with CP1 on (0.3)
- Group writes, room booking (needs Places), Find a time
