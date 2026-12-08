import Foundation
import CalendarCore

// MULTI-ACCOUNT-PLAN step 5: the From picker across accounts and what changing From does to a draft. Pure (or driven
// through `MailSync` / `DraftSession`) so CoreSelfTest runs the same code the composer calls (Accounts05Tests.swift).
// No user-facing text here: the app supplies the quoted-history header labels and localises the gate codes.

// MARK: From choices

/// One entry of the From picker: an identity of one account. Equal identities in two accounts are two choices.
public struct FromChoice: Hashable, Sendable, Identifiable {
    public var accountId: String
    public var identity: SendIdentity
    public init(accountId: String, identity: SendIdentity) { self.accountId = accountId; self.identity = identity }
    public var id: String {
        [accountId, identity.address.lowercased(), identity.mailbox.lowercased(), identity.mode.rawValue].joined(separator: "\u{1E}")
    }
    public var tagged: AccountTagged<SendIdentity> { AccountTagged(accountId: accountId, value: identity) }
}

/// The picker's section for one account (registry order).
public struct FromChoiceGroup: Hashable, Sendable, Identifiable {
    public var accountId: String
    public var title: String
    public var colour: AccountColour
    public var choices: [FromChoice]
    public var id: String { accountId }
}

public enum FromChoices {
    /// What one open account knows about its own From identities.
    public struct Source: Sendable {
        public var account: Account
        /// The signed-in user of that account (nil = not known yet).
        public var me: EmailAddress?
        /// The account's configured identities: own aliases, send-as / send-on-behalf, shared mailboxes it knows.
        public var identities: [SendIdentity]
        public init(account: Account, me: EmailAddress?, identities: [SendIdentity]) {
            self.account = account; self.me = me; self.identities = identities
        }
    }

    /// One group per open account, in the given (registry) order. Each group holds only that account's own identities
    /// (no identity is ever copied into another account), the self-send ones first, duplicates dropped. An account
    /// without configured identities offers its signed-in user; one that knows neither offers nothing (no group).
    public static func build(_ sources: [Source]) -> [FromChoiceGroup] {
        var out: [FromChoiceGroup] = []
        var seenAccounts = Set<String>()
        for s in sources where seenAccounts.insert(s.account.id).inserted {
            var ids = s.identities
            if !ids.contains(where: { $0.mode == .selfSend }), let me = s.me, !me.address.isEmpty {
                ids.insert(SendIdentity(address: me.address, name: me.name), at: 0)
            }
            var seen = Set<String>(), choices: [FromChoice] = []
            for i in ids.filter({ $0.mode == .selfSend }) + ids.filter({ $0.mode != .selfSend }) {
                let c = FromChoice(accountId: s.account.id, identity: i)
                if seen.insert(c.id).inserted { choices.append(c) }
            }
            guard !choices.isEmpty else { continue }
            out.append(FromChoiceGroup(accountId: s.account.id, title: s.account.title, colour: s.account.colour, choices: choices))
        }
        return out
    }

    public static func all(_ groups: [FromChoiceGroup]) -> [FromChoice] { groups.flatMap(\.choices) }
}

// MARK: Default From

public enum FromDefault {
    /// The From a new composer starts with.
    /// - reply / reply all / forward: the account that holds the message (`sourceAccount`, the row's account in All
    ///   Inboxes): its mailbox identity (`ReplyIdentity.pick`), else the identity the message was addressed to
    ///   (`AccountIdentityDefault.replyIdentity`), else that account's primary identity. Never another account's.
    /// - new: `newMailAccount` (the focused account, or the registry default in All Inboxes): the selected mailbox's
    ///   identity, else its primary self-send identity.
    public static func pick(kind: MailDraft.Kind, sourceAccount: String?, message: MailMessage?, mailbox: String,
                            newMailAccount: String?, groups: [FromChoiceGroup]) -> FromChoice? {
        func own(_ acc: String?) -> [FromChoice] { groups.first { $0.accountId == acc }?.choices ?? [] }
        func primary(_ list: [FromChoice]) -> FromChoice? { list.first { $0.identity.mode == .selfSend } ?? list.first }
        if kind != .new, let src = sourceAccount, let m = message {
            let mine = own(src)
            let ids = mine.map(\.identity)
            if let i = ReplyIdentity.pick(identities: ids, mailbox: mailbox, addressedTo: m.toRecipients + m.ccRecipients) {
                return FromChoice(accountId: src, identity: i)
            }
            if let t = AccountIdentityDefault.replyIdentity(receivedBy: src, message: m, identities: mine.map(\.tagged)) {
                let recipients = Set((m.toRecipients + m.ccRecipients).map { $0.address.lowercased() })
                if recipients.contains(t.value.address.lowercased()) { return FromChoice(accountId: src, identity: t.value) }
            }
            return primary(mine)
        }
        let mine = own(newMailAccount)
        let mb = mailbox.lowercased()
        if mb != "me", let shared = mine.first(where: { $0.identity.mailbox.lowercased() == mb }) { return shared }
        return primary(mine)
    }
}

// MARK: Changing From

public struct FromSwitchPlan: Equatable, Sendable {
    public enum LabelAction: Equatable, Sendable {
        /// The label exists in the new account's tenant: kept.
        case keep
        /// Not valid there (another tenant's id, or that tenant's labels aren't synced): removed; `requireNew` = the draft
        /// can't be sent until a label is picked in the new tenant.
        case remove(requireNew: Bool)
        case none
    }
    /// The draft lives in another account now: save it there, then delete it from the old one.
    public var moveDraft: Bool
    /// The draft and its source message belong to different accounts (its wire shape is a new message, not
    /// createReply / createForward of an id the sending mailbox doesn't have).
    public var crossAccount: Bool
    public var crossTenant: Bool
    public var label: LabelAction
    /// The reply floor (original's label) only applies within the original's tenant (plan §4).
    public var keepsFloor: Bool

    /// - Parameters:
    ///   - draftAccount / target: the account the draft is in now / the one the new From belongs to.
    ///   - sourceAccount: the account of the replied-to / forwarded message (nil for new mail).
    ///   - labelId: the draft's current label; `targetTree` / `targetSynced`: the target account's own label engine.
    public static func plan(draftAccount: Account, target: Account, sourceAccount: Account?, labelId: String?,
                            targetTree: LabelTree, targetSynced: Bool) -> FromSwitchPlan {
        let move = draftAccount.id != target.id
        let src = sourceAccount ?? draftAccount
        let crossAccount = sourceAccount.map { $0.id != target.id } ?? false
        let crossTenant = src.id != target.id && !src.sameTenant(as: target)
        // A label id belongs to the tenant that published it: the same GUID in another tenant is another label (T4), so a
        // label never survives a tenant change. Removed → a new one is required, unless the target tenant (synced)
        // publishes no label at all.
        let label: LabelAction
        if let id = labelId, !id.isEmpty {
            if draftAccount.id == target.id || draftAccount.sameTenant(as: target) { label = .keep }
            else { label = .remove(requireNew: !targetSynced || !targetTree.appliable.isEmpty) }
        } else {
            label = .none
        }
        return FromSwitchPlan(moveDraft: move, crossAccount: crossAccount, crossTenant: crossTenant, label: label,
                              keepsFloor: sourceAccount == nil || !crossTenant)
    }
}

// MARK: Moving a draft between accounts

public enum DraftMove {
    public enum MoveError: Error, Equatable { case newAccountSaveFailed }

    /// Saves `draft` in `newSync`'s account (a fresh `DraftSession`: the old id never reaches the new account), then
    /// deletes the old server draft through `oldSync`. If the new save fails, nothing is deleted and the old session
    /// stays the composer's. Returns the new session (nil draft id = nothing was saved yet and nothing to move).
    @MainActor
    public static func move(_ draft: MailDraft, from old: DraftSession, oldSync: MailSync?, to newSync: MailSync) async throws -> DraftSession {
        let fresh = DraftSession()
        fresh.requestReadReceipt = old.requestReadReceipt
        guard old.draftId != nil else { return fresh }   // never saved: nothing to move, the next save goes to the new account
        do { _ = try await fresh.save(draft, sync: newSync) } catch { throw MoveError.newAccountSaveFailed }
        if let oldSync { await old.discard(sync: oldSync) }
        return fresh
    }
}

// MARK: Draft shape across accounts

public enum CrossAccountDraft {
    /// Header labels of the quoted block (supplied localised by the app).
    public struct QuoteLabels: Sendable {
        public var from, sent, to, cc, subject: String
        public init(from: String, sent: String, to: String, cc: String, subject: String) {
            self.from = from; self.sent = sent; self.to = to; self.cc = cc; self.subject = subject
        }
    }

    /// What goes to the sending account's server. A draft whose original lives in another account can't use
    /// createReply / createForward (that id isn't in the sending mailbox — the same id may even name another message
    /// there, T2): it goes out as a new message, its quoted history carried in the body.
    public static func wire(_ d: MailDraft, crossAccount: Bool) -> MailDraft {
        guard crossAccount, d.kind != .new else { return d }
        var w = d
        w.kind = .new; w.replyTo = nil; w.omitHistory = nil
        return w
    }

    /// The quoted history of `original` (body fetched through its own account) for a cross-account draft, in the shape
    /// `DraftCarry` / the editor carry: the user's part goes on top, the history below an Outlook-style header.
    public static func quote(original o: MailMessage, bodyHTML: String?, isHTML: Bool, sent: String,
                             labels: QuoteLabels) -> DraftCarry {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        func addr(_ a: EmailAddress) -> String { a.name.isEmpty ? esc(a.address) : "\(esc(a.name)) &lt;\(esc(a.address))&gt;" }
        var head = "<b>\(esc(labels.from))</b> \((o.from ?? o.sender).map(addr) ?? "")<br><b>\(esc(labels.sent))</b> \(esc(sent))<br>"
        if !o.toRecipients.isEmpty { head += "<b>\(esc(labels.to))</b> \(o.toRecipients.map(addr).joined(separator: "; "))<br>" }
        if !o.ccRecipients.isEmpty { head += "<b>\(esc(labels.cc))</b> \(o.ccRecipients.map(addr).joined(separator: "; "))<br>" }
        head += "<b>\(esc(labels.subject))</b> \(esc(o.subject))"
        var body = bodyHTML ?? esc(o.preview ?? "")
        if !isHTML { body = "<pre style=\"white-space:pre-wrap\">\(esc(body))</pre>" }
        else if let r = body.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            body = String(body[r.upperBound...])
            if let e = body.range(of: "</body>", options: [.caseInsensitive, .backwards]) { body = String(body[..<e.lowerBound]) }
        }
        return DraftCarry(prefix: "<html><body>",
                          suffix: "<hr style=\"display:inline-block;width:98%\"><div id=\"divRplyFwdMsg\">\(head)</div><br>\(body)</body></html>")
    }
}
