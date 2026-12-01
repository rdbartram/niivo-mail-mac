import Foundation
import CryptoKit
import CalendarCore
import MailCore
import TrustCore
import OfficeTools

// MULTI-ACCOUNT-PLAN step 6: sidebar account groups (layout, unread, collapse persistence, All Inboxes only with more
// than one account, locked / revoked groups show nothing, focus-then-open), T5 (AIContextScope through the real context
// builder + the agent router bound to the request account), T11 (notification text per account), the account shortcut
// scheme against every other digit chord, delegate rows, l10n and app wiring (source checks; CoreSelfTest can't link
// the app).

private func s6Root() -> URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
private func s6Source(_ path: String) -> String { (try? String(contentsOf: s6Root().appendingPathComponent(path), encoding: .utf8)) ?? "" }

@MainActor func runAccounts06Tests() async {
    let idA = "oidA.tenantA", idB = "oidB.tenantB", idC = "oidC.tenantC"
    let accA = Account(id: idA, tenantId: "tenantA", username: "a@contoso.example", displayName: "Contoso", colour: .teal)
    let accB = Account(id: idB, tenantId: "tenantB", username: "b@fabrikam.example", displayName: "Fabrikam", colour: .rose)
    let accC = Account(id: idC, tenantId: "tenantC", username: "c@tailspin.example", displayName: "Tailspin", colour: .amber)
    let order: (MailFolder, MailFolder) -> Bool = { $0.displayName < $1.displayName }
    // Both accounts use the same folder id for their Inbox (Graph ids are per mailbox; nothing stops a collision).
    let inboxB = MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox, unreadCount: 4)
    let archB = MailFolder(id: "arch", displayName: "Archive", wellKnown: .archive, unreadCount: 0)
    let subB = MailFolder(id: "sub", displayName: "Projects", parentId: "arch", unreadCount: 2)
    let sharedB = MailFolder(id: "s-in", displayName: "Inbox", wellKnown: .inbox, unreadCount: 9, mailbox: "support@fabrikam.example")
    let favsB: [FavouriteItem] = [.folder(id: "sub", mailbox: "me"), .folder(id: "s-in", mailbox: "support@fabrikam.example"),
                                  .tray(.replyLater), .folder(id: "gone", mailbox: "me")]

    let groups = s6Source("CompliantCalendar/SidebarAccountGroups.swift")
    section("Accounts 0.3 step 6: sidebar groups — layout")
    let inputs: [String: SidebarAccountInput] = [
        idA: SidebarAccountInput(state: .open, unread: 3),
        idB: SidebarAccountInput(state: .open, unread: 4, folders: [inboxB, archB, subB, sharedB], favourites: favsB),
        idC: SidebarAccountInput(state: .locked, unread: 7, folders: [inboxB], favourites: favsB),
    ]
    let l = SidebarAccountGroups.layout(accounts: [accA, accB, accC], inputs: inputs, focused: idA, collapsed: [],
                                        showAllInboxes: true, order: order)
    check(l.grouped && l.groups.map(\.id) == [idA, idB, idC], "more than one account → one group per account, registry order")
    check(l.groups.map(\.unread) == [3, 4, nil], "unread per account; a locked account shows no count")
    check(l.groups[0].showsLiveBlocks && l.groups[0].folders.isEmpty && l.groups[0].favourites.isEmpty,
          "focused group renders the live sidebar, no snapshot rows")
    let gB = l.groups[1]
    check(gB.folders.map(\.folder.id) == ["arch", "inbox"], "other open account: its own top-level folders only (no shared mailbox, no subfolder)")
    check(gB.favourites.map(\.folder.id) == ["sub"], "its folder favourites of its own mailbox, existing ones only (no trays, no shared, no gone)")
    let gC = l.groups[2]
    check(gC.state == .locked && gC.folders.isEmpty && gC.favourites.isEmpty && !gC.showsLiveBlocks,
          "locked account: its state only, none of its folders' content")
    let revoked = SidebarAccountGroups.layout(accounts: [accA, accB], inputs: [idA: inputs[idA]!, idB: SidebarAccountInput(state: .removed, unread: 4, folders: [inboxB])],
                                              focused: idA, collapsed: [], showAllInboxes: true, order: order)
    check(revoked.groups[1].state == .removed && revoked.groups[1].folders.isEmpty && revoked.groups[1].unread == nil,
          "revoked / wiped account: its state only, no folders, no count")
    for st in [SidebarAccountState.opening, .signInNeeded] {
        let g = SidebarAccountGroups.layout(accounts: [accA, accB], inputs: [idB: SidebarAccountInput(state: st, unread: 2, folders: [inboxB])],
                                            focused: idA, collapsed: [], showAllInboxes: true, order: order).groups[1]
        check(g.folders.isEmpty && g.unread == nil, "\(st.rawValue): no folders, no count")
    }
    let focusedLocked = SidebarAccountGroups.layout(accounts: [accA, accB], inputs: [idA: SidebarAccountInput(state: .locked)],
                                                    focused: idA, collapsed: [], showAllInboxes: true, order: order)
    check(!focusedLocked.groups[0].showsLiveBlocks, "a locked focused account doesn't render its live blocks either")
    let ids = (gB.favourites + gB.folders).map(\.id) + [SidebarAccountGroups.rowId(account: idA, folderId: "inbox", favourite: false)]
    check(Set(ids).count == ids.count && !ids.contains("inbox"), "row ids keyed by (account, folder): the same folder id in two accounts doesn't collide")
    check(l.showsAllInboxes, "All Inboxes at the top with more than one account")
    let single = SidebarAccountGroups.layout(accounts: [accA], inputs: inputs, focused: idA, collapsed: [idA], showAllInboxes: true, order: order)
    check(!single.grouped && !single.showsAllInboxes && single.groups.isEmpty, "one account: no groups, no All Inboxes, the plain sidebar")
    let hidden = SidebarAccountGroups.layout(accounts: [accA, accB], inputs: inputs, focused: idA, collapsed: [], showAllInboxes: false, order: order)
    check(!hidden.showsAllInboxes, "All Inboxes hidden when its show / hide setting is off")
    let col = SidebarAccountGroups.layout(accounts: [accA, accB, accC], inputs: inputs, focused: idA, collapsed: [idA, idB], showAllInboxes: true, order: order)
    check(col.groups[0].collapsed && !col.groups[0].showsLiveBlocks && col.groups[1].collapsed && col.groups[1].folders.isEmpty
          && col.groups[1].unread == 4, "collapsed groups show their header (with unread) and nothing below")

    section("Accounts 0.3 step 6: A4 — other open accounts' groups are visible accounts")
    check(l.visibleAccounts == [idB], "open, non-focused groups are visible in the main window (locked C isn't)")
    check(col.visibleAccounts == [idB], "a collapsed group still shows its unread count, so it stays visible")
    let open: Set<String> = [idA, idB]
    check(SidebarAccountGroups.visibleAccounts(accounts: [idA, idB, idC], focused: idA, isOpen: { open.contains($0) }) == l.visibleAccounts
          && SidebarAccountGroups.visibleAccounts(accounts: [idA], focused: nil, isOpen: { _ in true }).isEmpty,
          "the cheap A4 rule (TrustWiring) matches the layout's")
    let focusedSignIn = SidebarAccountGroups.layout(accounts: [accA, accB], inputs: [idA: SidebarAccountInput(state: .open, unread: 1)],
                                                    focused: idA, collapsed: [], showAllInboxes: true, order: order)
    check(focusedSignIn.groups[0].showsLiveBlocks, "the focused account keeps its live sidebar")
    check(groups.contains("if app.trust.hidesContent { return SidebarAccountInput(state: .locked) }")
          && groups.components(separatedBy: "if s === app.session {").last?.contains("mailTokenNeedsInteraction") == true,
          "app: a focused account needing sign-in keeps its cached sidebar (only lock hides it)")

    section("Accounts 0.3 step 6: collapse state persisted per account")
    let suite = "niivo.selftest.sidebar.\(UUID().uuidString)"
    if let d = UserDefaults(suiteName: suite) {
        var c = SidebarCollapseState.load(d)
        check(c.ids.isEmpty, "nothing collapsed by default")
        c.toggle(idB); c.set(idC, collapsed: true); c.save(d)
        var back = SidebarCollapseState.load(d)
        check(back.isCollapsed(idB) && back.isCollapsed(idC) && !back.isCollapsed(idA), "collapsed groups survive a relaunch")
        check(d.stringArray(forKey: "sidebar.collapsedAccounts.v1") == [idB, idC].sorted(), "persisted under a stable key, account ids only")
        back.toggle(idB); back.prune(known: [idA, idB]); back.save(d)
        check(SidebarCollapseState.load(d).ids.isEmpty, "expand + a removed account's entry pruned")
        d.removePersistentDomain(forName: suite)
    } else { check(false, "temp defaults suite") }

    section("Accounts 0.3 step 6: header unread = the badge's number")
    do {
        let st = try MailStore(url: nil, key: SymmetricKey(size: .bits256))
        try st.replace(folders: [inboxB, archB, subB], mailbox: "me")
        try st.replace(folders: [sharedB], mailbox: "support@fabrikam.example")
        check(SidebarAccountGroups.inboxUnread(store: st, mailboxes: ["me"]) == 4, "own Inbox unread")
        check(SidebarAccountGroups.inboxUnread(store: st, mailboxes: ["me", "support@fabrikam.example"]) == 13,
              "Inbox of each badge mailbox, summed (what MailNotifier hands MailBadge)")
        check(SidebarAccountGroups.inboxUnread(store: st, mailboxes: []) == 0, "no badge mailboxes → 0")
        // Favourites are read, never written, for a non-focused store (FavouritesList.load would persist a first-run list).
        check(st.sealed(FavouritesList.self, for: FavouritesList.key) == nil, "reading favourites of an untouched store writes nothing")
    } catch { check(false, "store for unread: \(error)") }
    let notifier = s6Source("CompliantCalendar/MailNotifier.swift")
    check(notifier.contains("SidebarAccountGroups.inboxUnread(store: src.store, mailboxes: s.mailboxes.sorted())"),
          "MailNotifier's badge count uses the same function as the headers")

    section("Accounts 0.3 step 6: focus, then open the folder")
    let has: (String) -> Bool = { $0 == "arch" }
    check(SidebarAccountGroups.openAfterFocus(target: idB, folderId: "arch", focusedNow: idB, contentShown: true, folderExists: has) == .select("arch"),
          "focus moved and the folder is there → selected")
    check(SidebarAccountGroups.openAfterFocus(target: idB, folderId: "arch", focusedNow: idA, contentShown: true, folderExists: has) == .stay,
          "focus refused (unsaved draft, switch in progress) → nothing selected in A's model")
    check(SidebarAccountGroups.openAfterFocus(target: idB, folderId: "arch", focusedNow: idB, contentShown: false, folderExists: has) == .stay,
          "content hidden (locked / wipe notice) → nothing selected")
    check(SidebarAccountGroups.openAfterFocus(target: idB, folderId: "zzz", focusedNow: idB, contentShown: true, folderExists: has) == .stay
          && SidebarAccountGroups.openAfterFocus(target: idB, folderId: nil, focusedNow: idB, contentShown: true, folderExists: has) == .stay,
          "unknown folder / header click → focus only")

    section("Accounts 0.3 step 6: T5 — AI context never mixes accounts")
    let me = EmailAddress(name: "Me", address: "a@contoso.example"), them = EmailAddress(name: "Them", address: "t@x.example")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let msgA = MailMessage(id: "mA", folderId: "in", conversationId: "cA", subject: "Alpha plan", from: them, toRecipients: [me], received: now)
    let msgB = MailMessage(id: "mB", folderId: "in", conversationId: "cB", subject: "Bravo secret", from: them, toRecipients: [me], received: now)
    let engine = CachedLabelPolicyEngine(labels: FixtureCalendarService.labels, synced: true)
    let gate = AIGatePolicy(engine: engine, cloudAccess: .followLabels, onDeviceAccess: .followLabels, allowedProviders: nil, aiMaxPriority: Int.max)
    var input = AIContextInput(me: me, account: idA, aiAllowed: true)
    input.now = now
    input.setOpen((msgB, "me"), account: idB)          // a reader of account B
    input.setDraft(("Bravo draft", nil), account: idB)
    input.setRelated([StoryMember(message: msgA, mailbox: "me")], account: idA)
    input.setAgenda([AIContextEvent(start: now, end: now.addingTimeInterval(1_800), subject: "Bravo board", labelId: nil)], account: idB)
    let pack = AIContextPack.build(input, gate: gate, tier: .cloud)
    check(!pack.contains("Bravo secret") && !pack.contains("Bravo draft") && !pack.contains("Bravo board") && !pack.contains("\"mB\""),
          "B's open message, draft and agenda never reach A's request")
    check(input.open == nil && input.draft == nil && input.agenda.isEmpty && input.related.count == 1, "parts of another account are dropped at the builder")
    var own = AIContextInput(me: me, account: idA, aiAllowed: true)
    own.setOpen((msgA, "me"), account: idA)
    check(AIContextPack.build(own, gate: gate, tier: .cloud).contains("Alpha plan"), "the request account's own open message is in the pack")
    var off = AIContextInput(me: me, account: idA, aiAllowed: false)
    off.setOpen((msgA, "me"), account: idA)
    check(off.open == nil && !AIContextPack.build(off, gate: gate, tier: .cloud).contains("Alpha plan"), "AI off for the account → no part at all")
    check(AIRequestScope.route(content: [], focused: idA) == .run(account: idA)
          && AIRequestScope.route(content: [idA, idA], focused: idA) == .run(account: idA)
          && AIRequestScope.route(content: [idA, idB], focused: idA) == .refuse(.mixedAccounts)
          && AIRequestScope.route(content: [idB], focused: idA) == .refuse(.otherAccount),
          "request account: own content runs, mixed or another account's selection is refused")

    section("Accounts 0.3 step 6: T5 — agent router bound to the request account")
    var cA = ServerConfig(); cA.accountId = idA; cA.allowDrafts = false; cA.allowTriage = false
    var cB = ServerConfig(); cB.accountId = idB; cB.allowDrafts = false; cB.allowTriage = false
    if let bA = try? await Backend.make(cA), let bB = try? await Backend.make(cB) {
        let sA = MCPServer.agent(backend: bA, audit: AuditSink.make(fixtures: true, path: nil))
        let sB = MCPServer.agent(backend: bB, audit: AuditSink.make(fixtures: true, path: nil))
        let routerA = AccountToolRouter.bound(to: sA, aliases: [FixtureMailService.me.address])
        let routerB = AccountToolRouter.bound(to: sB, aliases: [FixtureMailService.me.address])
        check(routerA.resolve(argumentsJSON: "{}") == idA && routerB.resolve(argumentsJSON: "{}") == idB, "no account named → the request account")
        check(routerA.resolve(argumentsJSON: "{\"account\":\"\(FixtureMailService.me.address.uppercased())\"}") == idA, "its own sign-in address resolves to it")
        check(routerA.resolve(argumentsJSON: "{\"account\":\"\(idB)\"}") == nil, "another signed-in account is not reachable from A's request")
        let r = await routerA.call("mail_list_folders", argumentsJSON: "{}")
        check(!r.isError && r.text.contains(idA) && !r.text.contains(idB), "A's request is answered by A only, tagged A")
        let refused = await routerA.call("mail_list_folders", argumentsJSON: "{\"account\":\"\(idB)\"}")
        check(refused.isError && !refused.text.contains(idB + "\""), "naming B in A's request is refused")
        let viaB = await routerB.call("mail_list_folders", argumentsJSON: "{}")
        check(!viaB.isError && viaB.text.contains(idB) && !viaB.text.contains(idA), "B's request is answered by B only")
    } else { check(false, "fixture backends per account start") }
    let aiModel = s6Source("CompliantCalendar/AIAssistModel.swift"), tools = s6Source("OfficeTools/AgentTools.swift")
    check(aiModel.contains("AccountToolRouter.bound(to: server(tier: tier)") && aiModel.contains("accountId: account)")
          && aiModel.contains("AppAgentToolbox(account: requestAccount,") && tools.contains("fixtureMail: nil, accountId: accountId)"),
          "app: the in-app agent (executor and claude relay) runs over a backend carrying the request account")
    check(aiModel.contains("AIContextInput(me: mail.me ?? EmailAddress(name: \"\", address: \"\"), account: acct, aiAllowed: requestAIAllowed)")
          && aiModel.contains("i.setOpen((m, mb), account: owner)") && aiModel.contains("account: c.accountId ?? acct)")
          && aiModel.contains("guard assistant != nil, agentRefusal == nil"),
          "app: the context pack tags every part with its account; All Inboxes selections of another account refuse the agent")

    check(aiModel.contains("func reset() { requestEpoch &+= 1") && aiModel.components(separatedBy: "requestEpoch == epoch").count >= 8,
          "app: a request started under one account drops its result once focus moved (no late A answer in B, no B search for A)")

    section("Accounts 0.3 step 6: T11 — notification text per account")
    let labelled = MailMessage(id: "n1", folderId: "in", conversationId: "c", subject: "Board numbers", from: them, toRecipients: [me],
                               received: now, labelId: FixtureMailService.labelHighlyConfidential)
    let plain = MailMessage(id: "n2", folderId: "in", conversationId: "c2", subject: "Lunch", from: them, toRecipients: [me], received: now, preview: "Pizza?")
    var strict = ContentPolicy.open; strict.redactDetails = true
    let tA = MailNotificationText.render(plain, policy: strict, mailboxTitle: nil, confirmed: true, accountTitle: "Contoso")
    let tB = MailNotificationText.render(plain, policy: .open, mailboxTitle: nil, confirmed: true, accountTitle: "Fabrikam")
    check(tA.restricted && !tA.title.contains("Them") && !tA.subtitle.contains("Lunch") && tA.subtitle == "Contoso",
          "A's policy redacts A's notification; the account name stays")
    check(!tB.restricted && tB.title == "Them" && tB.subtitle == "Fabrikam · Lunch",
          "B's notification under B's own policy (no strictest-wins), account name first")
    let tL = MailNotificationText.render(labelled, policy: .open, mailboxTitle: nil, confirmed: true, accountTitle: "Fabrikam")
    check(tL.restricted && !tL.subtitle.contains("Board"), "a labelled message stays generic whatever the account")
    let one = MailNotificationText.render(plain, policy: .open, mailboxTitle: nil, confirmed: true, accountTitle: nil)
    check(one.subtitle == "Lunch", "one account: no account name")
    check(notifier.contains("MailNotificationText.withAccount(t, accountTitle: accountTitle?())"), "app: the notifier renders the subtitle through T11's function")

    section("Accounts 0.3 step 6: account shortcuts are unique")
    let chords = AccountShortcuts.all
    check(chords.count == 9 && Set(chords).count == 9 && chords.first?.description == "⌥⇧⌘1" && chords.last?.description == "⌥⇧⌘9",
          "⌥⇧⌘1…9, one per account")
    check(AccountShortcuts.chord(forIndex: 9) == nil && AccountShortcuts.chord(forIndex: -1) == nil, "no shortcut past the ninth account")
    check(Set(chords).isDisjoint(with: AccountShortcuts.reserved), "no clash with the app's or the system's digit chords (\(Set(chords).intersection(AccountShortcuts.reserved)))")
    // Every literal digit shortcut in the app, parsed from the sources: none collides with another or with an account.
    let fm = FileManager.default
    let appDir = s6Root().appendingPathComponent("CompliantCalendar")
    let files = ((try? fm.contentsOfDirectory(atPath: appDir.path)) ?? []).filter { $0.hasSuffix(".swift") }
    let re = try! NSRegularExpression(pattern: #"keyboardShortcut\("([0-9])",\s*modifiers:\s*(\[[^\]]*\]|\.[a-z]+)\)"#)
    var literal: [ShortcutChord] = []
    for f in files {
        let src = (try? String(contentsOf: appDir.appendingPathComponent(f), encoding: .utf8)) ?? ""
        for m in re.matches(in: src, range: NSRange(src.startIndex..., in: src)) {
            let key = (src as NSString).substring(with: m.range(at: 1)), mods = (src as NSString).substring(with: m.range(at: 2))
            var sm: ShortcutModifiers = []
            if mods.contains("command") { sm.insert(.command) }
            if mods.contains("option") { sm.insert(.option) }
            if mods.contains("control") { sm.insert(.control) }
            if mods.contains("shift") { sm.insert(.shift) }
            literal.append(ShortcutChord(key, sm))
        }
    }
    check(literal.count >= 10, "found the app's literal digit shortcuts (\(literal.count))")
    check(Set(literal).count == literal.count, "no two literal digit shortcuts are the same chord")
    check(Set(literal).isSubset(of: Set(AccountShortcuts.reserved)), "every literal digit shortcut is in the declared table (\(Set(literal).subtracting(AccountShortcuts.reserved)))")
    check(Set(literal).isDisjoint(with: chords), "no literal digit shortcut uses an account chord")
    let views = s6Source("CompliantCalendar/AccountsViews.swift")
    check(views.contains(".accountShortcut(i)") && views.contains("AccountShortcuts.chord(forIndex: index)"),
          "app: View → Account items carry the account chords (and Settings shows them)")

    section("Accounts 0.3 step 6: delegate and shared mailboxes per account")
    let rows = AccountMailboxes.rows(mailboxes: ["me", "boss@contoso.example", "support@contoso.example", "Boss@contoso.example", "room@contoso.example"],
                                     identities: [SendIdentity(address: "a@contoso.example", name: "A"),
                                                  SendIdentity(address: "boss@contoso.example", name: "Boss", mailbox: "boss@contoso.example", mode: .sendOnBehalf),
                                                  SendIdentity(address: "support@contoso.example", name: "Support", mailbox: "support@contoso.example", mode: .sendAs)])
    check(rows.map(\.kind) == [.delegate, .shared, .opened] && rows.map(\.mailbox) == ["boss@contoso.example", "support@contoso.example", "room@contoso.example"],
          "own mailbox excluded, once each, send on behalf → delegate, send as → shared, none → opened")

    section("Accounts 0.3 step 6: app wiring")
    let shell = s6Source("CompliantCalendar/MailShell.swift"), classic = s6Source("CompliantCalendar/MailViews.swift")
    let trustW = s6Source("CompliantCalendar/TrustWiring.swift")
    check(shell.contains("SidebarAccountsModel.shared.layout(app)") && classic.contains("SidebarAccountsModel.shared.layout(app)")
          && shell.contains("if groups.showsAllInboxes { AllInboxesSidebarRow() }") && classic.contains("if groups.showsAllInboxes { Section { AllInboxesSidebarRow() } }"),
          "both skins: All Inboxes on top, then one group per account")
    check(!shell.contains("SidebarAccountPicker") && !classic.contains("SidebarAccountsSwitcher") && !views.contains("struct SidebarAccountPicker"),
          "the stopgap switcher is gone (View → Account stays)")
    let rowsBody = groups.components(separatedBy: "struct SidebarAccountRows").dropFirst().first?.components(separatedBy: "private struct BrandRow").first ?? ""
    check(!rowsBody.isEmpty && !rowsBody.contains(".tag("), "another account's rows are untagged (the List selection only takes focused ids)")
    check(groups.contains("app.sessions.rowSession(id), let store = rs.mailStore") && !groups.contains("FavouritesList.load("),
          "other accounts are read through their own open, unlocked session; favourites read only")
    check(groups.contains("await app.accounts.focus(id, app: app)") && groups.contains("SidebarAccountGroups.openAfterFocus("),
          "a folder click focuses through the existing path, then opens only if focus moved")
    check(trustW.contains("SidebarAccountsModel.shared.visibleAccounts(self)"), "A4: expanded groups join the window's visible accounts")
    check(s6Source("CompliantCalendar/AccountSession.swift").contains("SidebarAccountsModel.shared.refresh()   // step 6"),
          "a suspended session's group drops to its state at once")
    let smart = s6Source("CompliantCalendar/MailOrganiseViews.swift")
    check(smart.contains("if multiAccount {}") && groups.contains("VirtualFolder.allAccounts") && groups.contains("MailListUI.shared.showUnifiedInbox"),
          "All Inboxes leaves the smart views block when it sits on top (same virtual id, same setting)")

    section("Accounts 0.3 step 6: l10n")
    let keys: [String] = {
        let re = try! NSRegularExpression(pattern: "L\\(\"((?:[^\"\\\\]|\\\\.)*)\"")
        let src = groups + views
        return re.matches(in: src, range: NSRange(src.startIndex..., in: src)).map { (src as NSString).substring(with: $0.range(at: 1)) }
    }() + ["Open the message in its account to use AI", "Select messages from one account"]
    let catURL = s6Root().appendingPathComponent("CompliantCalendar/Resources/Localizable.xcstrings")
    let cat = (try? JSONSerialization.jsonObject(with: Data(contentsOf: catURL)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
    var missing: [String] = [], sharp: [String] = []
    for k in Set(keys) {
        guard let loc = (cat[k] as? [String: Any])?["localizations"] as? [String: Any] else { missing.append(k); continue }
        for lang in ["de", "fr", "it"] {
            let entry = loc[lang] as? [String: Any]
            let plural = (((entry?["variations"] as? [String: Any])?["plural"] as? [String: Any])?["other"] as? [String: Any])?["stringUnit"] as? [String: Any]
            guard let v = ((entry?["stringUnit"] as? [String: Any]) ?? plural)?["value"] as? String, !v.isEmpty else { missing.append("\(lang): \(k)"); continue }
            if lang == "de" && v.contains("ß") { sharp.append(k) }
        }
    }
    check(keys.count >= 30 && missing.isEmpty, "step 6 strings translated DE / FR / IT (\(keys.count) keys; missing \(missing.prefix(3)))")
    check(sharp.isEmpty, "Swiss German: no ß in step 6 strings")
}
