# Context panel beside the reader and composer (0.3, BACKLOG §11 P0)

Plan 2026-11-30. A passive panel, no model call: built only from local sealed indexes (StoryEngine, PeopleHistory,
PromiseLedger, cached attachment metadata). The AI gets nothing new from it.

## 1. Reuse
| Need | Where |
|---|---|
| Related threads (seed-centric) | `MailCore/StoryEngine.swift` `related(messageId:limit:)`; `scores` per member. **Never `story(messageId:)`** in the panel. `aiRelatedMin` stays the AI bar |
| App cache | `CompliantCalendar/StoryViews.swift` `StoryHub.loadRelated` (off-main, limit 6 → 8), `StoryHub.related[id].policy`, `screenPolicy(readerId:)`, `close()` on lock |
| Related strip | `RelatedStrip` in StoryViews, mounted in `MailReader.swift`; reading pane only |
| People | `MailCore/AIAssistPeople.swift` `PeopleHistory.candidates` / `.compute(visible:triage:)` (awaitingMe/awaitingThem, last contact) |
| Graph | `MailCore/CommGraph.swift`: ungated aggregates. Don't show raw; `OfficeTools/PeopleTools.swift` re-verifies against gated mail (SearchTests:267 intent) |
| Promises | `MailCore/PromisesEngine.swift` `PromiseLedger.promises(conversationId:)`, `.open(now:)`, `markDone`; `PromisesViews.swift` `PromisesModel.byConversation`; `PromiseReaderLine` shows only the first |
| AI pack / gate | `AIAssistContext.swift` `AIContextPack.build`; `AIAssistGate.swift` `AIGatePolicy.exposure` — unchanged |
| Display policy | `CalendarCore/Compliance.swift` `ContentPolicy`; `MailPolicy.swift`. **`redactDetails` does not cover unknown label or encrypted mail** — `ReaderGates` checks `.unknown` and `bodyIsProtected` separately; the panel needs a stricter rule than `RelatedStrip.row` |
| Attachments | `MailMessage.attachments` (names already stripped by `sanitizeForCache` for protected/unknown/private). Attachment *text* is never shown |
| Prefs / export | `MailViewPreferences.swift` (copy `cleanList`), `SettingsExport.View` in `Extras02*.swift`, toggle UI near `Accessibility.swift:388` |
| Layout | niivo `MailShell.swift` (`.right`/`.bottom`/`.off`, `NSplitHandle`, `MailChrome.listWidth`); classic `MailViews.swift` `NavigationSplitView` / `classicReader` |
| Composer hosts | `MailComposer.swift` `ComposerView`: inline in pane (brand), sheet (classic, `MailWindows.swift`), pop-out windows (`SecondaryWindow(captureBlocked: false)` — no shield) |

## 2. UX
- **niivo, pane right:** third column `reader | NSplitHandle | ContextPanel`, `MailChrome.contextWidth` 280 (240–380).
  Pane bottom: panel right of the reader in the lower half. Pane off: none.
- **Classic:** `.inspector` on `classicReader`, `inspectorColumnWidth(min:240, ideal:280, max:380)`; fallback HStack
  column if inspector misbehaves inside the split view.
- **Never** in message windows, .eml viewers, pop-out composers, compact Desk tiles, Today Flow, Signal, group reader.
- Reader narrower than 520 pt → collapse to a 28 pt rail that expands as an overlay.
- **Composer:** brand inline composer → same column in composer mode; classic sheet → trailing column when ≥ 860 pt;
  pop-out → none (tooltip "Context shows in the main window only.").
- **Sections** (collapsible, memory only):
  1. Related threads — ≤ 5, one per conversation: sender, subject, date, mailbox chip, label glyph; "Show all N".
     Reader: `related(seed)`. Composer reply/forward: `related(original)`; new mail: ≤ 3 recent conversations with the
     first To person (`PeopleHistory.recent`). Click selects, double-click opens a window.
  2. People — reader: sender + ≤ 3 To/Cc; composer: tokens, ≤ 4. Name, internal/external, last contact,
     waiting on you / them · N, company (`MailDomains.companyKey`).
  3. Open asks & promises — all of the conversation's + open ones whose counterpart is a panel person (≤ 5): kind,
     text, due (overdue red), Done, click opens source.
  4. Files — names from rows the panel already holds, no inline, de-duplicated by name+size, ≤ 6, click opens the
     source message. No download / attach in v1.
  5. Footer "Worked out on this Mac. Nothing is sent to AI." + optional "Ask niivo about this…" (existing agent sheet).
- **States:** locked (seed `redactDetails`) · seed protected/unknown (Related empty, note) · not indexed yet ·
  stories off by org (`gate.allows(.onDevice) == false`; people/promises/files still work) · empty lines · skeleton
  only after 300 ms.
- **Toggle:** `MailViewPreferences.contextPanel` (`mail.contextPanel`, default true), View ▸ Show/Hide Context Panel
  ⌥⌘I (check for conflicts), reader capsule / classic toolbar button, Settings toggle, `SettingsExport.View.contextPanel: Bool?`.

## 3. Gating
New pure rule in MailCore: `ContextRowDisplay { full, metadata(reason), hidden }`,
`ContextPanelRules.display(_ p: ContentPolicy, isPrivate: Bool)`.

| Class | Related | People | Promise | Files |
|---|---|---|---|---|
| `redactDetails` | hidden, not counted | not counted | hidden | none |
| own private | "Private message" + date, no sender | counted | kind + due only | none |
| unknown label | "Protected message" + date | counted | kind + due | none |
| encrypted / `!aiMayReadContent` | sender + protected subject | counted | kind + due | none |
| **watermark or preventScreenCapture (decided 2026-11-30)** | metadata ("Protected message" + date) | counted | kind + due | none |
| known label, unencrypted | sender + subject + glyph, never a snippet | yes | text | names |
| unlabelled | full | yes | text | names |

- Never a snippet, preview, body or attachment text.
- Seed `redactDetails` → whole panel locked, nothing computed.
- People only if ≥ 1 non-hidden message in this mailbox names them; no CommGraph neighbours or project chips in v1.
- Promise text only if its source row is `full` at render time.
- `ContextPanelHub.policy` = merge of shown members → merged into `MailModel.screenPolicy` (next to STORY-HOOK).
  `reset()` from `StoryHub.close()`, `PromisesModel.reset()`, `KnowledgeHub.reset()` (lock / sign-out / wipe).
- Memory only; logs counts only (`[Context] related=… people=… promises=… files=… hidden=… ms=…`).
- AI unchanged: `AIAssistModel.contextPack` keeps `relatedForAI`; panel shares the one `related()` snapshot.

## 4. Performance
- One `related()` call per open message (StoryHub, limit 8, keep `scores`); `RelatedStrip` hides when the panel
  shows Related (`isShowingRelated(for:)`).
- `ContextPanelHub.load` = one `Task.detached(priority: .utility)`: `PeopleHistory.candidates` ≤ 4 people with
  `sentScan: 500`, promise filter, attachment metadata. Main actor only assigns the snapshot.
- `.task(id: seedKey)` starts with a 250 ms sleep (J/K runs cancel before work); only when the panel is visible.
- LRU 40 snapshots (`messageId|recipientsHash`), people cache per address 5 min; StoryHub generation ticks re-read
  only the in-memory related; promises refresh on PromisesModel publish.
- Budget: p95 < 150 ms off-main on 20k messages (`PerfLog.log("context.build")`); composer recompute on recipient
  change, 500 ms debounce, never on body keystrokes.
- Attach `.task(id:)` to a real container, not a conditional `Group` (never fires when empty).

## 5. Files
New: `MailCore/ContextPanel.swift` (rules, `ContextPanelInput`, `ContextPanelSnapshot` + states, `ContextPanelBuilder`,
`ContextPanelLayout.shows/collapsed` with hosts pane/classicDetail/composerInline/composerSheet/messageWindow/
composerWindow/deskCompact) · `CompliantCalendar/ContextPanelViews.swift` (`ContextPanelHub` singleton @Observable,
`ContextPanel`, `ContextPanelToggle`, `// CONTEXT-HOOK`) · `CoreSelfTest/ContextPanelTests.swift` (+ main.swift).
Changed: MailViewPreferences, SettingsExport, StoryViews, MailShell (+ MailChrome.contextWidth), MailViews, MailModel
`screenPolicy`, MailWindows (classic sheet), MailReader (inline composer mode, capsule button), menu (View), Settings
toggle, PromisesViews, Localizable.xcstrings, docs (BACKLOG §11, CLICK-THROUGH-0.3 "Context panel" block, AI-UX).

## 6. Tests (ContextPanelTests)
1 rule matrix incl. watermark/preventScreenCapture → metadata · 2 no-leak: unique tokens in sensitive fixtures never
appear in `String(describing: snapshot)` · 3 locked seed · 4 protected/unknown seed · 5 panel policy carries
preventScreenCapture, hidden contributes nothing · 6 related() not story() (StoryTests t1 case) + source scan that
ContextPanelViews/StoryViews don't contain `.story(messageId:` · 7 person only in hidden mail not listed · 8 promises
text nil for metadata source, cross-thread included, hidden excluded · 9 files rules · 10 composer mode · 11 layout
hosts + 520 pt collapse · 12 prefs default/round-trip, export with and without the field · 13 states · 14 l10n via
L10n02Tests.

## 7. l10n
All `L()`, DE/FR/IT in the catalog, Swiss German without ß, matching specifiers; "Show all %lld" needs one/other.
Keys: Context, Context panel, Show/Hide Context Panel, Related threads, People, Open asks & promises, Files, You
promised, They asked, Due %@, Last contact %@, Waiting on you · %lld, Waiting on them · %lld, Show all %lld, the
state messages, empty lines, footer, "Context shows in the main window only.", "Ask niivo about this…",
Internal/External. Reuse "Private message", "Protected message" (check it's a key), "Related", "Done".

## 8. Risks / UNVERIFIED by hand
Co-location leak (mitigated by screenPolicy merge + watermark rule) · counts only from `compute(visible:)` ·
PeopleHistory cost on big mailboxes · width on 13" (default-on to review after click-through) · ⌥⌘I conflicts ·
classic inspector in split view · composer sheet sizing. By hand: placement/resize both skins, fast J/K no flicker,
capture shield with a protected member, locked/protected seeds, composer modes, Done from the panel, export toggle,
DE/FR/IT at 240 pt, perf on a real mailbox. Check in code: MailChrome width persistence, PromiseDisplay wording for
text-less promises, whether StoryEngine features own private mail.
