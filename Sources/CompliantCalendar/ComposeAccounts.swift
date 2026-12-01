import SwiftUI
import AccountSessions
import CalendarCore
import MailCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 5: From across accounts + the cross-account forward gate (ACCOUNTS.md A7). The rules live in
// MailCore (CrossAccount.swift: verdict codes; CrossAccountCompose.swift: choices, default From, From switch plan, draft
// move, wire shape), driven by CoreSelfTest (Accounts05Tests.swift). Here: the app's one resolver for a composer's
// account (`composeRoute`), the localised gate text, the grouped picker, the block banner, the confirm sheet and the
// header chip.
//
// Rule: a draft is saved and sent through ITS account's session only — its MailSync (store + Graph service), its label
// engine and its Purview tenant (the msip_labels SiteId). The source message's checks (usage rights, protection, the
// gate) go through the source account's session. Neither ever falls back to the focused account.

// MARK: - Gate text (MailCore carries codes + arguments only)

enum ForwardGateText {
    static func message(_ r: ForwardGateReason) -> String {
        func a(_ i: Int) -> String { i < r.args.count ? r.args[i] : "" }
        switch r.code {
        case .encrypted:
            return L("This message is encrypted by %1$@'s organisation. It can't be sent from %2$@, which belongs to another organisation.", a(0), a(1))
        case .labelUnresolved:
            return L("This message has a sensitivity label that can't be checked (labels not synced for %@). It can't be sent from another organisation's account.", a(0))
        case .protectedLabel:
            return L("“%1$@” protects this message. It can't be sent from %2$@, which belongs to another organisation.", a(0), a(1))
        case .sourceCopyOutBlocked:
            return L("%1$@'s policy doesn't allow its content to be copied out, so it can't be sent from %2$@.", a(0), a(1))
        case .attachmentsBlocked:
            return L("%@'s policy doesn't allow its attachments to leave the app, so they can't be forwarded from another organisation's account.", a(0))
        case .policyUnavailable:
            return L("The policy of %@ isn't available, so this can't be sent across organisations.", a(0))
        case .labelledLeavesTenant:
            return L("This message is labelled “%1$@” by %2$@'s organisation. Sending it from %3$@ takes it outside that organisation, and the label won't be applied there.", a(0), a(1), a(2))
        case .leavesTenant:
            return L("This message belongs to %1$@'s organisation. Sending it from %2$@ takes it outside that organisation.", a(0), a(1))
        }
    }
}

// MARK: - The composer's account

extension MailModel {
    /// What a draft is saved and sent through: one account's own session.
    struct ComposeRoute {
        let accountId: String?
        let sync: MailSync
        let store: MailStore?
        let engine: CachedLabelPolicyEngine
        let settings: MailSettings
        let me: EmailAddress?
        /// The focused account (this model's own session, or fixtures).
        let focused: Bool
        let session: AccountSession?
    }

    /// The route of `accountId`: the focused session (or fixtures) through this model, any other open, unlocked account
    /// through its own session (`SessionHub.rowSession`). nil = not available → nothing is saved or sent.
    func composeRoute(_ accountId: String?) -> ComposeRoute? {
        if accountId == nil || accountId == session?.accountId {
            if accountId == nil, session != nil { return nil }   // a live draft always names its account
            guard let sync else { return nil }
            return ComposeRoute(accountId: accountId, sync: sync, store: store, engine: compliance, settings: settings,
                                me: me, focused: true, session: session)
        }
        guard let id = accountId, let s = hub?.rowSession(id), let sy = s.mailSync else { return nil }
        let st = s.mailSettings ?? ((try? s.mailStore?.settings()) ?? nil) ?? MailSettings()
        return ComposeRoute(accountId: id, sync: sy, store: s.mailStore, engine: s.compliance, settings: st, me: s.mailMe,
                            focused: false, session: s)
    }

    func route(of c: ComposerState) -> ComposeRoute? { composeRoute(c.accountId) }
    func sourceRoute(of c: ComposerState) -> ComposeRoute? { composeRoute(c.sourceAccountId ?? c.accountId) }

    /// The draft account's label engine; none → an empty, unsynced engine (every label reads as unknown: fails closed).
    func composeEngine(_ c: ComposerState) -> CachedLabelPolicyEngine { route(of: c)?.engine ?? CachedLabelPolicyEngine() }
    func composeLabelPolicy(_ c: ComposerState) -> ContentPolicy {
        composeEngine(c).policy(labelId: c.labelId, isPrivate: false, access: .own)
    }
    /// The original's policy under its own account's engine (fails closed without it).
    func originalPolicy(_ c: ComposerState) -> ContentPolicy? {
        guard let o = c.original else { return nil }
        guard let r = sourceRoute(of: c) else { return MailContentPolicy.failClosed(for: o) }
        return MailContentPolicy.policy(for: o, mailbox: r.store?.mailbox(forFolder: o.folderId) ?? "me", engine: r.engine)
    }
    func originalMailbox(_ c: ComposerState) -> String {
        guard let o = c.original else { return "me" }
        return sourceRoute(of: c)?.store?.mailbox(forFolder: o.folderId) ?? "me"
    }

    /// Account + source default once a composer is shown (step 3 rule: it belongs to the attached session), and the
    /// msip_labels tenant read live from the draft account's session (nil once it ends; fixtures: the focused path).
    func adoptAccount(_ c: ComposerState) {
        if c.accountId == nil { c.accountId = session?.accountId }
        if c.original != nil, c.sourceAccountId == nil { c.sourceAccountId = c.accountId }
        if c.stampTenant == nil, c.accountId != nil { installStampTenant(c) }
    }

    func installStampTenant(_ c: ComposerState) {
        c.stampTenant = { [weak self, weak c] in
            guard let self, let c else { return nil }
            return self.composeRoute(c.accountId)?.session?.purviewTenant
        }
    }

    // MARK: From choices

    /// The grouped From picker: one group per open, unlocked account (registry order), each with only its own
    /// identities (aliases, send as / on behalf, shared mailboxes it knows). Fixtures: one unnamed group.
    func fromChoiceGroups() -> [FromChoiceGroup] {
        guard let hub, session != nil else {
            let acct = Account(id: "", tenantId: nil, username: "")
            return FromChoices.build([.init(account: acct, me: me, identities: settings.identities)])
        }
        let open = hub.availableForMixedViews
        var order = accountOrder().filter { open.contains($0.id) }
        for id in open where !order.contains(where: { $0.id == id }) {   // registry not loaded yet
            order.append(Account(id: id, tenantId: Account.tenant(fromHomeAccountId: id), username: ""))
        }
        let sources: [FromChoices.Source] = order.compactMap { a in
            guard let r = composeRoute(a.id) else { return nil }
            return .init(account: a, me: r.me, identities: r.settings.identities)
        }
        return FromChoices.build(sources)
    }

    /// The choice the picker shows as selected: a pending one first, else the draft's own.
    func fromSelection(_ c: ComposerState) -> FromChoice? {
        if let p = c.pendingFrom { return p }
        return c.from.map { FromChoice(accountId: c.accountId ?? "", identity: $0) }
    }

    /// The default From of a new composer (FromDefault, MailCore).
    func defaultFrom(kind: MailDraft.Kind, sourceAccount: String?, message: MailMessage?, mailbox: String,
                     newMailAccount: String?) -> FromChoice? {
        FromDefault.pick(kind: kind, sourceAccount: sourceAccount ?? "", message: message, mailbox: mailbox,
                         newMailAccount: newMailAccount ?? "", groups: fromChoiceGroups())
    }

    func accountTitle(_ id: String?) -> String {
        guard let id, let a = accountOf(id) else { return "" }
        return a.title
    }

    // MARK: The gate

    /// The forward gate for sending `c` from `sendingAccount`: nil = nothing to gate (same account, new mail, fixtures).
    func forwardGate(_ c: ComposerState, sendingAccount: String?) -> CrossAccountForward.Gate? {
        guard let subject = c.original ?? c.reopenedMessage else { return nil }
        let srcId = c.original != nil ? (c.sourceAccountId ?? c.accountId) : c.accountId
        guard let srcId, let sendId = sendingAccount, srcId != sendId else { return nil }
        guard let src = accountOf(srcId) else {
            return CrossAccountForward.Gate(verdict: .block(ForwardGateReason(.policyUnavailable, [srcId])), crossTenant: true, confirmation: nil)
        }
        guard let snd = accountOf(sendId) else {
            return CrossAccountForward.Gate(verdict: .block(ForwardGateReason(.policyUnavailable, [sendId])), crossTenant: true, confirmation: nil)
        }
        let sr = composeRoute(srcId)
        let tree = sr?.engine.labelTree() ?? LabelTree([])
        let labelKnown = subject.labelId.map { tree.label($0) != nil } ?? true
        let protected: Bool = {
            guard let r = sr else { return false }
            let mb = r.store?.mailbox(forFolder: subject.folderId) ?? "me"
            return labelKnown && MailContentPolicy.policy(for: subject, mailbox: mb, engine: r.engine).bodyIsProtected
        }()
        let verdict = CrossAccountForward.evaluate(original: subject, sourceAccount: src, sourceTree: tree,
                                                   treeSynced: sr?.engine.isPolicySynced ?? false, sending: snd,
                                                   encrypted: protected, carriesAttachments: c.kind == .forward || c.original == nil,
                                                   sourcePolicy: forwardPolicyOf(srcId), sendingPolicy: forwardPolicyOf(sendId))
        return CrossAccountForward.gate(verdict, source: src, sending: snd)
    }

    /// `CrossAccountForward.step` with this composer's acceptances (MailCore decides; tested in Accounts05Tests).
    func gateStep(_ c: ComposerState, sendingAccount: String?) -> CrossAccountForward.Step {
        CrossAccountForward.step(forwardGate(c, sendingAccount: sendingAccount)) {
            c.acceptedGates.contains(gateKey(c, sendingAccount: sendingAccount, $0))
        }
    }

    /// Send is disabled while the gate blocks the pending or current From, or a required label is missing.
    func sendDisabledByGate(_ c: ComposerState) -> Bool {
        if case .blocked = gateStep(c, sendingAccount: pendingTarget(c)) { return true }
        return c.needsNewLabel && c.labelId == nil
    }

    func gateKey(_ c: ComposerState, sendingAccount: String?, _ r: ForwardGateReason) -> String {
        let srcId = c.original != nil ? (c.sourceAccountId ?? c.accountId) : c.accountId
        return CrossAccountForward.acceptanceKey(source: srcId ?? "", sending: sendingAccount ?? "", reason: r)
    }

    private func pendingTarget(_ c: ComposerState) -> String? {
        c.pendingFrom.map { $0.accountId.isEmpty ? nil : $0.accountId } ?? c.accountId
    }

    /// The banner / sheet state for the composer right now (the pending From, else the draft's own account).
    func gateShown(_ c: ComposerState) -> CrossAccountForward.Gate? { forwardGate(c, sendingAccount: pendingTarget(c)) }

    /// The user picked a From. Same account: the identity changes in place. Another account: through the gate; the
    /// draft moves only once it passes (blocked → stays, banner; a warning → confirm sheet first).
    func chooseFrom(_ c: ComposerState, _ choice: FromChoice) {
        let target = choice.accountId.isEmpty ? nil : choice.accountId
        if target == c.accountId {
            c.pendingFrom = nil; c.showGateConfirm = false
            if c.from != choice.identity { c.from = choice.identity }
            return
        }
        c.pendingFrom = choice
        c.gateSendPending = false
        switch gateStep(c, sendingAccount: target) {
        case .blocked: return   // the banner explains; Send stays disabled until another From is picked
        case .confirm: c.showGateConfirm = true
        case .proceed: Task { await moveDraft(c) }
        }
    }

    /// Confirm sheet: accepted (one acceptance per source / sending / verdict).
    func acceptGate(_ c: ComposerState) {
        c.showGateConfirm = false
        let target = pendingTarget(c)
        if let r = forwardGate(c, sendingAccount: target)?.confirmation {
            c.acceptedGates.insert(gateKey(c, sendingAccount: target, r))
        }
        let thenSend = c.gateSendPending, at = c.gateSendAt
        c.gateSendPending = false
        if c.pendingFrom != nil {
            Task {
                await moveDraft(c)
                if thenSend, c.pendingFrom == nil { send(c, at: at) }
            }
        } else if thenSend {
            send(c, at: at)
        }
    }

    /// Confirm sheet: "Don't send" — back to the draft's own From, nothing moved.
    func declineGate(_ c: ComposerState) {
        c.showGateConfirm = false; c.gateSendPending = false
        c.pendingFrom = nil
    }

    /// Moves the draft to the pending From's account: in the composer's save chain (an autosave can't recreate the old
    /// draft meanwhile), gate re-checked inside, saved in the new account first, deleted from the old one after.
    func moveDraft(_ c: ComposerState) async {
        guard let choice = c.pendingFrom else { return }
        _ = await c.editor.serialSave { [weak self] in await self?.moveDraftNow(c, to: choice) ?? false }
    }

    private func moveDraftNow(_ c: ComposerState, to choice: FromChoice) async -> Bool {
        guard c.pendingFrom == choice else { return false }
        // A reopened draft whose body hasn't loaded would be saved empty in the new account and deleted in the old one.
        if c.session.loading { c.error = L("Wait for the saved draft to finish loading."); return false }
        let targetId: String? = choice.accountId.isEmpty ? nil : choice.accountId
        switch gateStep(c, sendingAccount: targetId) {
        case .blocked: return false
        case .confirm: c.showGateConfirm = true; return false
        case .proceed: break
        }
        guard let target = composeRoute(targetId) else {
            c.error = L("%@ isn't available right now.", accountTitle(targetId)); return false
        }
        let old = route(of: c)
        guard let tid = targetId, let tgtAcc = accountOf(tid), let curId = c.accountId, let draftAcc = accountOf(curId) else {
            c.error = L("%@ isn't available right now.", accountTitle(targetId)); return false
        }
        let plan = FromSwitchPlan.plan(draftAccount: draftAcc, target: tgtAcc, sourceAccount: c.sourceAccountId.flatMap(accountOf),
                                       labelId: c.labelId, targetTree: target.engine.labelTree(), targetSynced: target.engine.isPolicySynced)
        // Snapshot: a failed save in the new account leaves the composer as it was.
        let snapAccount = c.accountId, snapFrom = c.from, snapCross = c.crossAccount, snapCarried = c.editor.carried
        let snapHistory = c.editor.historyHTML, snapLocal = c.localHistory, snapAtt = c.editor.attachments
        let snapCopied = c.copiedAttachments, snapServer = c.editor.serverAttachments, snapFloor = c.floorLabelId
        func rollbackContent() {
            c.editor.carried = snapCarried; c.editor.historyHTML = snapHistory; c.localHistory = snapLocal
            c.editor.attachments = snapAtt; c.copiedAttachments = snapCopied; c.editor.serverAttachments = snapServer
        }
        // A reopened draft's attachments live on its server copy (chips, never re-uploaded): they come along as files,
        // fetched through the old account (the reopened draft is always the focused account's), or the move is refused.
        if !c.editor.serverAttachments.isEmpty {
            guard let oldId = c.savedDraftId, isFocusedDraft(c), let svc = ComposeHub.shared.service else {
                c.error = L("Couldn't copy the draft's attachments to %@.", accountTitle(targetId)); return false
            }
            let mb = c.from.map { $0.mode == .selfSend ? "me" : $0.mailbox } ?? "me"
            var files: [OutgoingAttachment] = []
            for a in c.editor.serverAttachments {
                guard case let f?? = try? await svc.attachmentContent(messageId: oldId, attachment: a, mailbox: mb) else {
                    c.error = L("Couldn't copy the draft's attachments to %@.", accountTitle(targetId)); return false
                }
                files.append(f)
            }
            c.editor.attachments += files
            c.editor.serverAttachments = []
        }
        // Cross-account reply / forward: history (and a forward's attachments) through the SOURCE account's session.
        if plan.crossAccount, !c.crossAccount, let o = c.original {
            guard let src = sourceRoute(of: c) else {
                c.error = L("%@ isn't available right now.", accountTitle(c.sourceAccountId)); return false
            }
            if !c.omitHistory || c.kind == .forward {
                guard let full = try? await src.sync.fetchBody(id: o.id) else {
                    c.error = L("Couldn't load the original message from %@.", accountTitle(c.sourceAccountId)); return false
                }
                let carry = CrossAccountDraft.quote(original: o, bodyHTML: full.body, isHTML: full.bodyIsHTML,
                                                    sent: A11yPrefs.shared.regional.dateTime(o.sent ?? o.received),
                                                    labels: .init(from: L("From:"), sent: L("Sent:"), to: L("To:"), cc: L("Cc:"), subject: L("Subject:")))
                c.editor.carried = (carry.prefix, carry.suffix)
                c.editor.historyHTML = carry.historyDocument
                c.localHistory = true
            }
            let files = o.attachments.filter { !$0.isInline }
            if c.kind == .forward, !files.isEmpty {
                guard let svc = src.session?.mailService else {
                    rollbackContent()
                    c.error = L("Couldn't copy the original's attachments from %@.", accountTitle(c.sourceAccountId)); return false
                }
                let mb = src.store?.mailbox(forFolder: o.folderId) ?? "me"
                var copied: [OutgoingAttachment] = []
                for a in files {
                    guard let data = try? await svc.attachmentBytes(messageId: o.id, attachmentId: a.id, mailbox: mb) else {
                        rollbackContent()
                        c.error = L("Couldn't copy the original's attachments from %@.", accountTitle(c.sourceAccountId)); return false
                    }
                    copied.append(OutgoingAttachment(name: a.name, contentType: a.contentType, data: data))
                }
                c.editor.attachments += copied
                c.copiedAttachments = Set(copied.map(\.id))
            }
        } else if !plan.crossAccount, c.crossAccount {
            // Back in the original's account: createReply / createForward carry the history and attachments again.
            if c.localHistory { c.editor.carried = nil; c.editor.historyHTML = nil; c.localHistory = false }
            c.editor.attachments.removeAll { c.copiedAttachments.contains($0.id) }
            c.copiedAttachments = []
        }
        c.accountId = targetId; c.from = choice.identity; c.crossAccount = plan.crossAccount
        installStampTenant(c)
        let labelBefore = c.labelId, neededBefore = c.needsNewLabel
        if case .remove(let req) = plan.label { c.dropLabelForTenantChange(requireNew: req) }
        if plan.keepsFloor { c.restoreFloor(tree: target.engine.labelTree()) }
        do {
            c.session = try await DraftMove.move(c.draft(), from: c.session, oldSync: old?.sync, to: target.sync)
        } catch {
            c.accountId = snapAccount; c.from = snapFrom; c.crossAccount = snapCross
            rollbackContent()
            c.setFloor(snapFloor)
            if let l = labelBefore { c.setLabel(l, engine: old?.engine ?? CachedLabelPolicyEngine()) }
            c.needsNewLabel = neededBefore
            c.error = L("Couldn't save the draft in %1$@. It stays in %2$@.", accountTitle(targetId), accountTitle(snapAccount))
            return false
        }
        c.pendingFrom = nil
        c.savedAt = c.session.savedAt
        identityChanged(c)
        return true
    }

    /// Send-time checks of step 5, before anything else: nil = may go on; "" = the confirm sheet is up.
    func crossAccountSendBlock(_ c: ComposerState, at: Date?) -> String? {
        if let p = c.pendingFrom {
            switch gateStep(c, sendingAccount: p.accountId.isEmpty ? nil : p.accountId) {
            case .blocked(let b): return ForwardGateText.message(b)
            case .confirm: c.gateSendPending = true; c.gateSendAt = at; c.showGateConfirm = true
            case .proceed:   // accepted / nothing to confirm, but the move hasn't happened (failed / running): retry it
                Task { await moveDraft(c); if c.pendingFrom == nil { send(c, at: at) } }
            }
            return ""
        }
        switch gateStep(c, sendingAccount: c.accountId) {   // re-checked: labels / policy may have changed since
        case .blocked(let b): return ForwardGateText.message(b)
        case .confirm: c.gateSendPending = true; c.gateSendAt = at; c.showGateConfirm = true; return ""
        case .proceed: break
        }
        if c.needsNewLabel && c.labelId == nil {
            return L("Choose a sensitivity label of %@ — the previous label belongs to another organisation.", accountTitle(c.accountId))
        }
        return nil
    }

    /// Whether the composer's account is the focused one (AI, OneDrive, voice learning and the Purview policy SDK follow
    /// focus — step 5 deviation).
    func isFocusedDraft(_ c: ComposerState) -> Bool { c.accountId == nil || c.accountId == session?.accountId }
}

// MARK: - Views

/// The account a draft is sent from (header chip), shown once more than one account is open.
struct ComposerAccountChip: View {
    @Environment(AppModel.self) private var app
    var composer: ComposerState
    var body: some View {
        if app.mail.fromChoiceGroups().count > 1, let id = composer.accountId,
           let a = app.accounts.accounts.first(where: { $0.id == id }) {
            HStack(spacing: 4) {
                AccountDot(colour: a.colour, size: 7)
                Text(L("Sending from %@", a.title)).lineLimit(1)
            }
            .font(app.theme.brand ? app.skin.mono(NV.Size.labelSm) : .caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color(nsColor: a.colour.color).opacity(0.12), in: Capsule())
            .accessibilityElement(children: .combine)
        }
    }
}

/// The grouped From picker (both skins): one section per account, its identities under it.
struct ComposerFromMenu: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var composer: ComposerState
    var body: some View {
        let mail = app.mail
        let groups = mail.fromChoiceGroups()
        let sel = mail.fromSelection(composer)
        let multi = groups.count > 1
        Menu {
            ForEach(groups) { g in
                Section(multi ? g.title : "") {
                    ForEach(g.choices) { ch in
                        Toggle(ComposerFromRow.describe(ch.identity),
                               isOn: Binding(get: { sel == ch }, set: { if $0 { mail.chooseFrom(composer, ch) } }))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                if multi, let a = app.accounts.accounts.first(where: { $0.id == sel?.accountId }) { AccountDot(colour: a.colour, size: 7) }
                if let f = sel?.identity, f.mode != .selfSend { MailboxBadge(mailbox: f.mailbox, size: 14) }
                Text(L("From")).foregroundStyle(.secondary)
                Text(sel.map { $0.identity.mode == .selfSend ? $0.identity.address : ComposerFromRow.describe($0.identity) } ?? L("Choose")).lineLimit(1)
            }
            .font(skin.brand ? skin.sans(NV.Size.bodySm) : .caption)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(sel.map { ComposerFromRow.describe($0.identity) } ?? L("From"))
        .accessibilityLabel(L("From"))
    }
}

/// Block banner: why this From can't send the message (Send is refused), or that a new label is needed.
struct ComposerGateBanner: View {
    @Environment(AppModel.self) private var app
    var composer: ComposerState
    var body: some View {
        if let b = app.mail.gateShown(composer)?.block {
            HStack(alignment: .top, spacing: 8) {
                NSymbol("lock.trianglebadge.exclamationmark").foregroundStyle(app.skin.danger)
                VStack(alignment: .leading, spacing: 4) {
                    Text(ForwardGateText.message(b)).font(.callout)
                    if composer.pendingFrom != nil {
                        Button(L("Keep the current From")) { app.mail.declineGate(composer) }.nvButton(app.skin, .quiet).font(.caption)
                    }
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(app.skin.danger.opacity(0.12), in: app.skin.rounded)
            .accessibilityElement(children: .combine)
        } else if composer.needsNewLabel && composer.labelId == nil {
            HStack(alignment: .top, spacing: 8) {
                NSymbol("tag").foregroundStyle(.orange)
                Text(L("The label was removed: it belongs to another organisation. Choose a label of %@ before sending.",
                       app.mail.accountTitle(composer.accountId))).font(.callout)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12), in: app.skin.rounded)
        }
    }
}

extension View {
    /// Confirm sheet of the forward gate (labelled or allowed content leaving its organisation).
    func forwardGateSheet(_ c: ComposerState, mail: MailModel) -> some View {
        modifier(ForwardGateSheet(composer: c, mail: mail))
    }
}

private struct ForwardGateSheet: ViewModifier {
    @Bindable var composer: ComposerState
    let mail: MailModel
    func body(content: Content) -> some View {
        let msg = mail.gateShown(composer)?.confirmation.map(ForwardGateText.message) ?? ""
        content.confirmationDialog(L("Send from another organisation?"), isPresented: $composer.showGateConfirm, titleVisibility: .visible) {
            Button(composer.gateSendPending ? L("Send anyway") : L("Use this From")) { mail.acceptGate(composer) }
            Button(L("Don't send"), role: .cancel) { mail.declineGate(composer) }
        } message: {
            Text(msg)
        }
    }
}
