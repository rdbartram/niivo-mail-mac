import Foundation
import CryptoKit
import AccountSessions
import CalendarCore
import MailCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 4: All Inboxes + unified search across accounts. T2 (keyset paging across stores, same id in
// two stores), T4 (window capture / copy-out strictest over the accounts a mixed list shows; row policy per account),
// cross-account bulk + one undo, search hits open in their own session, locked / revoked accounts drop out. Drives the
// MailCore / AccountSessions code AllInboxesModel calls, with real stores, real MailSync engines and the real hub.

private func m4(_ id: String, folder: String, at t: Double, label: String? = nil) -> MailMessage {
    var m = MailMessage(id: id, folderId: folder, conversationId: "c-\(id)", subject: "Subject \(id)",
                        from: EmailAddress(name: "Sender", address: "s@contoso.example"), toRecipients: [],
                        received: Date(timeIntervalSince1970: t), isRead: false, flag: FollowUpFlag(status: .notFlagged),
                        categories: [], hasAttachments: false)
    m.labelId = label
    return m
}

@MainActor func runAccounts04Tests() async {
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let idA = "0a0a0a0a-1111-4000-8000-000000000001.\(tA)", idB = "0b0b0b0b-2222-4000-8000-000000000002.\(tB)"

    // MARK: T2
    section("Accounts 0.3 step 4 T2: All Inboxes keyset paging across two stores (same id in both)")
    do {
        let sa = try mailStore(), sb = try mailStore()
        try sa.upsert(folder: MailFolder(id: "inA", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
        try sa.upsert(folder: MailFolder(id: "inA2", displayName: "Inbox", wellKnown: .inbox, mailbox: "shared@contoso.example"))
        try sb.upsert(folder: MailFolder(id: "inB", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
        try sb.upsert(folder: MailFolder(id: "arcB", displayName: "Archive", wellKnown: .archive, mailbox: "me"))
        let base = 1_800_000_000.0
        var aMsgs: [MailMessage] = [], bMsgs: [MailMessage] = []
        for i in 0..<23 {   // same-second ties inside and across accounts on purpose (i / 3)
            aMsgs.append(m4(String(format: "m%02d", i), folder: i % 4 == 0 ? "inA2" : "inA", at: base - Double(i / 3) * 60 + 0.4))
        }
        for i in 0..<19 { bMsgs.append(m4(String(format: "m%02d", i * 2), folder: "inB", at: base - Double(i / 2) * 60)) }
        bMsgs.append(m4("dup", folder: "inB", at: base + 30)); aMsgs.append(m4("dup", folder: "inA", at: base + 30))
        try sa.upsert(messages: aMsgs); try sb.upsert(messages: bMsgs + [m4("archived", folder: "arcB", at: base + 999)])
        let sources = [UnifiedInbox.AccountSource(accountId: idA, store: sa, folderIds: UnifiedInbox.inboxes(store: sa, mailboxes: ["me", "shared@contoso.example"])),
                       UnifiedInbox.AccountSource(accountId: idB, store: sb, folderIds: UnifiedInbox.inboxes(store: sb, mailboxes: ["me"]))]
        func pageAll(_ size: Int) -> [AccountTagged<MailMessage>] {
            var loaded: [AccountTagged<MailMessage>] = []
            var cursor: AccountCursor?
            var guardN = 0
            repeat {
                let p = UnifiedInbox.page(accounts: sources, before: cursor, limit: size)
                loaded = UnifiedRows.mergePage(loaded, p)
                cursor = p.last.map(AccountCursor.init)
                guardN += 1
                if p.count < size { break }
            } while guardN < 100
            return loaded
        }
        let expected = (aMsgs.map { AccountTagged(accountId: idA, value: $0) } + bMsgs.map { AccountTagged(accountId: idB, value: $0) })
            .sorted { (Int64($0.value.received.timeIntervalSince1970), $0.accountId, $0.value.id) > (Int64($1.value.received.timeIntervalSince1970), $1.accountId, $1.value.id) }
            .map(\.key)
        for size in [1, 2, 3, 5, 7, 50] {
            let got = pageAll(size).map(\.key)
            check(got == expected, "T2: paged merge (page \(size)) equals the global (second, account, id) order (\(got.count)/\(expected.count))")
        }
        let all = pageAll(4)
        check(all.filter { $0.value.id == "dup" }.map(\.accountId).sorted() == [idA, idB].sorted(),
              "T2: the same message id in two stores stays two rows, one per account")
        check(Set(all.map(\.key)).count == all.count, "T2: no row repeats across pages")
        check(!all.contains { $0.value.id == "archived" }, "T2: only inbox folders")
        // Page boundary inside a same-second tie that spans both accounts and shares the id.
        let first = UnifiedInbox.page(accounts: sources, before: nil, limit: 1)
        check(first.first?.key == UnifiedRowKey(accountId: max(idA, idB), messageId: "dup"), "T2: tie on the second → account id desc first")
        let second = UnifiedInbox.page(accounts: sources, before: first.last.map(AccountCursor.init), limit: 1)
        check(second.first?.key == UnifiedRowKey(accountId: min(idA, idB), messageId: "dup"), "T2: the other account's same id follows on the next page")
        let again = UnifiedInbox.page(accounts: sources, before: first.last.map(AccountCursor.init), limit: 1)
        check(again == second, "T2: paging order is stable (same cursor → same page)")
        let k = UnifiedRowKey(accountId: idA, messageId: "x\u{1E}y")
        check(UnifiedRowKey(token: k.token) == k && UnifiedRowKey(token: "nosep") == nil, "row token round-trips")
        check(UnifiedRows.visible(all, available: [idA]).allSatisfy { $0.accountId == idA }, "visible: only available accounts")
    } catch { check(false, "T2 threw \(error)") }

    // MARK: Row policy per account (A1/A3) while A is focused
    section("Accounts 0.3 step 4 T4: row policy and window controls of a mixed list")
    do {
        let lbl = "11111111-2222-4333-8444-555555555555"
        // Same label id in both tenants on purpose: only B protects it.
        let engA = CachedLabelPolicyEngine(labels: [SensitivityLabel(id: lbl, name: "A General", priority: 0)], synced: true)
        let engB = CachedLabelPolicyEngine(labels: [SensitivityLabel(id: lbl, name: "B Secret", priority: 3, hasProtection: true)], synced: true)
        let rowB = AccountTagged(accountId: idB, value: m4("p1", folder: "inB", at: 1, label: lbl))
        let rowA = AccountTagged(accountId: idA, value: m4("p1", folder: "inA", at: 1, label: lbl))
        let engines = [idA: engA, idB: engB]
        let pol = UnifiedRows.policies([rowA, rowB], mailbox: { _ in "me" }, engine: { engines[$0] })
        check(pol[rowB.key]?.bodyIsProtected == true, "T4: B's protected row is gated by B's engine while A is focused")
        check(pol[rowA.key]?.bodyIsProtected == false, "T4: A's row with the same id and label id isn't affected by B")
        let noB = UnifiedRows.policies([rowB], mailbox: { _ in "me" }, engine: { $0 == idA ? engA : nil })
        if case .unknown = noB[rowB.key]?.labelState { check(true, "T4: no engine for B → B's row fails closed (never A's engine)") }
        else { check(false, "T4: no engine for B → B's row fails closed (never A's engine)") }

        let strict = TrustPolicy.byodDefault
        var loose = strict; loose.allowScreenCapture = true; loose.allowCopyOut = true; loose.aiAccess = .followLabels
        var tight = strict; tight.allowScreenCapture = false; tight.allowCopyOut = false; tight.aiAccess = .off
        var pols = TenantPolicies(device: loose, homeTenant: tA)
        pols.set(TenantPolicyLoad(tenantId: tA, loaded: LoadedPolicy(policy: loose, sources: []), origin: "none"))
        pols.set(TenantPolicyLoad(tenantId: tB, loaded: LoadedPolicy(policy: tight, sources: []), origin: "tenant:file"))
        let pB = ItemPolicy.effective(forAccount: idB, focused: idA, policies: pols, fallback: loose, restrictForPosture: false)
        let pA = ItemPolicy.effective(forAccount: idA, focused: idA, policies: pols, fallback: loose, restrictForPosture: false)
        check(pB == tight && pA == loose, "T4: B's row uses B's tenant policy while A is focused; A's stays A's (no strictest-wins per row)")
        // The window shows All Inboxes: its accounts are the list's accounts, not only the focused one.
        let shown = VisibleAccounts.of(focused: idA, windows: [rowA, rowB].map(\.accountId))
        let w = WindowTrustControls.strictest(shown.map { pols.policy(forTenant: Account.tenant(fromHomeAccountId: $0)) }, fallback: loose)
        check(shown == [idA, idB] && w == WindowTrustControls(allowScreenCapture: false, allowCopyOut: false),
              "T4: window capture + copy-out strictest across the accounts All Inboxes shows")
        let acct = pols.accountPolicies(tenantOf: [idA: tA, idB: tB])
        let shield = UnifiedRows.shielded([rowA, rowB]) { acct.rowShielded(account: $0) }
        check(shield.map(\.shielded) == [false, true], "T4: shielding per row (A's row not shielded by B)")
        check(acct.aiAccess(for: idA) == .followLabels && acct.aiAccess(for: idB) == .off, "T4: AI tier per account")
    }

    // MARK: Sessions: bulk split + one undo, search hit → own session, lock / revoke
    section("Accounts 0.3 step 4: cross-account bulk, unified search, lock / revoke")
    let hub = SessionHub<S3Session>()
    let a = S3Session(idA), b = S3Session(idB)
    hub.open(a); hub.open(b, focus: false)
    a.start(seed: 0xA); b.start(seed: 0xB)
    async let pa: Void = a.sync!.syncNow()
    async let pb: Void = b.sync!.syncNow()
    _ = await (pa, pb)
    func inbox(_ s: S3Session) -> [MailMessage] {
        guard let st = s.store, let f = try? st.folder(wellKnown: .inbox, mailbox: "me") else { return [] }
        return (try? st.messages(folderId: f.id, limit: 500)) ?? []
    }
    do {
        let ia = inbox(a), ib = inbox(b)
        check(ia.count >= 2 && ib.count >= 2, "both sessions have an inbox")
        let sources = [a, b].compactMap { s -> UnifiedInbox.AccountSource? in
            guard let st = s.store else { return nil }
            return UnifiedInbox.AccountSource(accountId: s.state.accountId, store: st, folderIds: UnifiedInbox.inboxes(store: st, mailboxes: ["me"]))
        }
        let rows = UnifiedInbox.page(accounts: sources, before: nil, limit: 500)
        check(rows.count == ia.count + ib.count, "All Inboxes holds both accounts' inbox rows")
        // Mixed selection: two of A, two of B, interleaved.
        let pick = [AccountTagged(accountId: idA, value: ia[0]), AccountTagged(accountId: idB, value: ib[0]),
                    AccountTagged(accountId: idA, value: ia[1]), AccountTagged(accountId: idB, value: ib[1])]
        let split = CrossAccountBulk.split(pick.map(\.key))
        check(split.map(\.accountId) == [idA, idB] && split[0].ids == [ia[0].id, ia[1].id] && split[1].ids == [ib[0].id, ib[1].id],
              "bulk: a mixed selection splits per account, list order kept")
        let stores: [String: MailStore] = [idA: a.store!, idB: b.store!]
        let plan = CrossAccountBulk.plan(.delete, targets: pick.map { ($0.key, $0.value, "me") }) { acc, w, mb in
            ((try? stores[acc]?.folder(wellKnown: w, mailbox: mb)) ?? nil)?.id
        }
        let delA = try a.store!.folder(wellKnown: .deleteditems, mailbox: "me")?.id
        check(plan.parts.count == 2 && plan.count == 4 && plan.undo.count == 2 && plan.removesFromList,
              "bulk: one plan, a part per account, inverse steps per account (one undo entry)")
        check(plan.parts.first { $0.accountId == idA }?.steps.allSatisfy { $0.action == .delete } == true && delA != nil,
              "bulk: A's part resolves against A's own store")
        let syncs: [String: MailSync] = [idA: a.sync!, idB: b.sync!]
        let r = await CrossAccountBulk.apply(plan.parts, engines: syncs)
        let goneA = !inbox(a).contains { $0.id == ia[0].id || $0.id == ia[1].id }
        let goneB = !inbox(b).contains { $0.id == ib[0].id || $0.id == ib[1].id }
        check(r.failed == 0 && r.done == 4 && goneA && goneB, "bulk delete: each account's engine deleted its own rows (\(r))")
        check(inbox(a).count == ia.count - 2 && inbox(b).count == ib.count - 2, "bulk delete: nothing else moved in either store")
        let u = await CrossAccountBulk.undo(plan.undo, engines: syncs)
        let backA = Set(inbox(a).map(\.id)).isSuperset(of: [ia[0].id, ia[1].id])
        let backB = Set(inbox(b).map(\.id)).isSuperset(of: [ib[0].id, ib[1].id])
        check(u.failed == 0 && backA && backB, "bulk undo: one undo restores both accounts (\(u))")
        let none = await CrossAccountBulk.apply(plan.parts, engines: [idA: a.sync!])
        check(none.failed >= 2, "bulk: an account without an engine fails its part; nothing goes through another account's engine")
        _ = await CrossAccountBulk.undo(plan.undo, engines: syncs)

        // Unified search: each store searched on its own, hits keep their account; a hit opens in its own session.
        // Searchable fixtures (indexed on upsert under each account's own persist policy). "zz-dup" exists in both.
        for (s, own) in [(a, "zz-a"), (b, "zz-b")] {
            guard let st = s.store, let fid = (try? st.folder(wellKnown: .inbox, mailbox: "me"))?.id else { continue }
            let eng = s.compliance
            st.setPersistPolicy { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng) }
            var x = m4(own, folder: fid, at: 1_900_000_000); x.subject = "Zebra quarterly \(own)"
            var d = m4("zz-dup", folder: fid, at: 1_900_000_100); d.subject = "Zebra quarterly shared"
            try st.upsert(messages: [x, d])
        }
        func local(_ s: S3Session, _ q: String) -> MailBoxResult {
            MailSearchBox.local(MailSearchBox.Request(text: q, scope: .allMailboxes, mailbox: "me", folderId: nil, allMailboxes: ["me"], typing: false), store: s.store!)
        }
        let merged = UnifiedSearch.merge([(idA, local(a, "zebra")), (idB, local(b, "zebra"))], sort: .newest, limit: 50)
        let hitB = merged.first { $0.accountId == idB && $0.value.id == "zz-b" }
        check(hitB != nil && merged.filter { $0.value.id == "zz-dup" }.count == 2 && merged.count == 4,
              "search: hits keep their account; the same id in both stores stays two hits (\(merged.count))")
        check(hub.focusedId == idA, "search: A has focus")
        if let hitB, let s = hub.rowSession(hitB.accountId) {
            check(s === b && s !== hub.focused, "search: B's hit resolves to B's session, not the focused one")
            check((try? s.store?.message(id: "zz-b", includeBody: false)) != nil && (try? a.store?.message(id: "zz-b", includeBody: false)) == nil,
                  "search: the hit opens from B's store")
        } else { check(false, "search: B's hit resolves to B's session") }
        let best = UnifiedSearch.merge([(idA, local(a, "zebra")), (idB, local(b, "zebra"))], sort: .bestMatch, limit: 3)
        check(best.count == 3 && Set(best.prefix(2).map(\.accountId)) == [idA, idB], "search: best match interleaves both accounts' rankings")
        check(SearchBoxKey.allAccounts.accepts(.allAccounts) && !SearchBoxKey.allAccounts.accepts(.account(idA))
              && !SearchBoxKey.account(idA).accepts(.account(idB)), "search box: a result for another key is dropped")

        // Lock / revoke: B's rows leave All Inboxes and B's rows can't be opened.
        var loaded = rows
        check(Set(hub.availableForMixedViews) == [idA, idB], "both accounts available")
        hub.lock(idB, reason: "revoked")
        check(hub.availableForMixedViews == [idA] && hub.rowSession(idB) == nil, "lock: B isn't available, its rows can't open")
        let vis = UnifiedRows.visible(loaded, available: Set(hub.availableForMixedViews))
        check(!vis.isEmpty && vis.allSatisfy { $0.accountId == idA }, "lock: B's rows disappear from All Inboxes")
        UnifiedRows.purge(&loaded, accounts: [idB])
        check(loaded.allSatisfy { $0.accountId == idA }, "lock: B's rows are purged from memory")
        hub.unlock(idB)
        check(hub.rowSession(idB) === b, "unlock: B's rows open again")
        hub.end(idB, reason: .wipe)
        check(hub.rowSession(idB) == nil && !hub.availableForMixedViews.contains(idB), "revoke / wipe: B's rows gone")
        check(hub.rowSession(idA) === a, "A unaffected")
    } catch { check(false, "step 4 sessions threw \(error)") }
}
