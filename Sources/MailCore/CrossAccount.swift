import Foundation
import CalendarCore

// MARK: - Mail across accounts (docs/ACCOUNTS.md A3, A5, A7)

/// Something that belongs to one account: a message row, a search hit, a notification, an AI context item.
public struct AccountTagged<Value: Sendable>: Sendable {
    public var accountId: String
    public var value: Value
    public init(accountId: String, value: Value) { self.accountId = accountId; self.value = value }
}

extension AccountTagged: Equatable where Value: Equatable {}

// MARK: Forwarding / replying from another tenant's account (A7)

/// Why the forward gate stopped or warns. MailCore carries only the code and its arguments; the app turns it into text
/// (`ForwardGateText`, CompliantCalendar) so no user-facing English lives here (MULTI-ACCOUNT-PLAN step 5).
public enum ForwardGateCode: String, Sendable, Codable, CaseIterable {
    /// Block: encrypted content (rpmsg wrapper, a foreign label that encrypts, or the protected-content path says so).
    /// Args: source account, sending account.
    case encrypted
    /// Block: a sensitivity label that can't be resolved in the source tenant (labels not synced / id unknown).
    /// Args: source account.
    case labelUnresolved
    /// Block: the source tenant's label applies protection. Args: label name, sending account.
    case protectedLabel
    /// Block: the source account's policy doesn't allow content to be copied out of it. Args: source, sending account.
    case sourceCopyOutBlocked
    /// Block: the source account's policy doesn't allow its attachments to leave the app. Args: source account.
    case attachmentsBlocked
    /// Block: the policy of one of the two accounts isn't loaded (fail closed). Args: that account.
    case policyUnavailable
    /// Confirm: labelled, unprotected content leaves its organisation. Args: label name, source, sending account.
    case labelledLeavesTenant
    /// Confirm: unlabelled content leaves its organisation (one acknowledgement per draft). Args: source, sending.
    case leavesTenant
}

/// A gate outcome with its arguments (account titles, label names: tenant data, never localised).
public struct ForwardGateReason: Equatable, Sendable, Hashable {
    public var code: ForwardGateCode
    public var args: [String]
    public init(_ code: ForwardGateCode, _ args: [String]) { self.code = code; self.args = args }
}

/// The parts of an account's trust policy the forward gate reads (TrustCore's `TrustPolicy.allowCopyOut` /
/// `allowAttachmentsDownload`; MailCore doesn't link TrustCore). nil at the call site = policy not loaded.
public struct ForwardPolicy: Equatable, Sendable {
    public var allowCopyOut: Bool
    public var allowAttachmentsDownload: Bool
    public init(allowCopyOut: Bool, allowAttachmentsDownload: Bool) {
        self.allowCopyOut = allowCopyOut; self.allowAttachmentsDownload = allowAttachmentsDownload
    }
}

public enum CrossAccountForward {
    public enum Verdict: Equatable, Sendable {
        /// Same tenant, or nothing labelled: no label warning (T6).
        case allow
        /// Labelled without protection: allowed only after the user confirms this warning.
        case confirm(ForwardGateReason)
        /// Encrypted, a label we can't resolve, or a policy that forbids it (fail closed): never.
        case block(ForwardGateReason)

        public var isBlock: Bool { if case .block = self { true } else { false } }
        public var reason: ForwardGateReason? {
            switch self { case .allow: nil; case .confirm(let r), .block(let r): r }
        }
    }

    /// Content that is encrypted: an rpmsg wrapper, or a foreign label whose metadata says it encrypts.
    public static func isEncrypted(_ m: MailMessage) -> Bool {
        m.labelOrigin == .foreignProtected
            || m.attachments.contains { $0.name.lowercased().hasSuffix(".rpmsg") || $0.contentType.lowercased().contains("rpmsg") }
    }

    /// - Parameters:
    ///   - original: the message being forwarded / replied to (owned by `sourceAccount`).
    ///   - sourceTree: the source account's own label tree (labels are only ever resolved in their own tenant).
    ///   - treeSynced: the source engine has synced its tenant's labels (false → a label can't be checked → block).
    ///   - sending: the account whose identity sends the draft.
    ///   - encrypted: extra signal from the protected-content path (decrypted body / licence present).
    ///   - carriesAttachments: the original's attachments go with the draft (a forward).
    ///   - sourcePolicy / sendingPolicy: each account's own trust policy; nil = not loaded → block. A policy only ever
    ///     tightens the label verdict, never loosens it.
    public static func evaluate(original: MailMessage, sourceAccount: Account, sourceTree: LabelTree, treeSynced: Bool,
                                sending: Account, encrypted: Bool = false, carriesAttachments: Bool,
                                sourcePolicy: ForwardPolicy?, sendingPolicy: ForwardPolicy?) -> Verdict {
        if sourceAccount.id == sending.id || sourceAccount.sameTenant(as: sending) {
            return .allow   // same organisation: the existing label floor (MailLabelFloor) applies as usual
        }
        guard let sp = sourcePolicy else { return .block(ForwardGateReason(.policyUnavailable, [sourceAccount.title])) }
        guard sendingPolicy != nil else { return .block(ForwardGateReason(.policyUnavailable, [sending.title])) }
        if !sp.allowCopyOut { return .block(ForwardGateReason(.sourceCopyOutBlocked, [sourceAccount.title, sending.title])) }
        if encrypted || isEncrypted(original) {
            return .block(ForwardGateReason(.encrypted, [sourceAccount.title, sending.title]))
        }
        if original.labelOrigin == .tenantUnknown {   // parsed without a tenant: reads as unknown, never unlabelled
            return .block(ForwardGateReason(.labelUnresolved, [sourceAccount.title]))
        }
        var label: SensitivityLabel?
        if let id = original.labelId?.lowercased(), !id.isEmpty {
            guard treeSynced, let l = sourceTree.label(id) else {
                return .block(ForwardGateReason(.labelUnresolved, [sourceAccount.title]))
            }
            if l.hasProtection { return .block(ForwardGateReason(.protectedLabel, [l.name, sending.title])) }
            label = l
        }
        // Attachments follow the message's verdict (they carry its label); the source policy may forbid copying them.
        if carriesAttachments, original.hasAttachments || !original.attachments.isEmpty, !sp.allowAttachmentsDownload {
            return .block(ForwardGateReason(.attachmentsBlocked, [sourceAccount.title]))
        }
        if let label { return .confirm(ForwardGateReason(.labelledLeavesTenant, [label.name, sourceAccount.title, sending.title])) }
        return .allow
    }

    /// The draft-level decision: a block stops it; anything else that crosses tenants needs one acknowledgement per
    /// (source, sending) pair — the label warning, or for unlabelled content the plain `leavesTenant` notice.
    public struct Gate: Equatable, Sendable {
        public var verdict: Verdict
        public var crossTenant: Bool
        /// The text the confirm sheet shows (nil = nothing to confirm).
        public var confirmation: ForwardGateReason?
        public var block: ForwardGateReason? { if case .block(let r) = verdict { r } else { nil } }
        public init(verdict: Verdict, crossTenant: Bool, confirmation: ForwardGateReason?) {
            self.verdict = verdict; self.crossTenant = crossTenant; self.confirmation = confirmation
        }
    }

    public static func gate(_ verdict: Verdict, source: Account, sending: Account) -> Gate {
        let cross = source.id != sending.id && !source.sameTenant(as: sending)
        switch verdict {
        case .block: return Gate(verdict: verdict, crossTenant: cross, confirmation: nil)
        case .confirm(let r): return Gate(verdict: verdict, crossTenant: cross, confirmation: r)
        case .allow:
            return Gate(verdict: verdict, crossTenant: cross,
                        confirmation: cross ? ForwardGateReason(.leavesTenant, [source.title, sending.title]) : nil)
        }
    }

    /// The one decision every caller takes (From change, the move itself, Send): blocked → stop with the reason; a
    /// confirmation not yet accepted → the sheet; otherwise go on. nil gate = nothing to gate.
    public enum Step: Equatable, Sendable { case proceed, confirm(ForwardGateReason), blocked(ForwardGateReason) }
    public static func step(_ gate: Gate?, accepted: (ForwardGateReason) -> Bool) -> Step {
        guard let gate else { return .proceed }
        if let b = gate.block { return .blocked(b) }
        if let r = gate.confirmation, !accepted(r) { return .confirm(r) }
        return .proceed
    }

    /// What one acceptance covers: this source account, this sending account, this verdict. A From change to another
    /// account, or a tightened verdict at send, needs a new acceptance.
    public static func acceptanceKey(source: String, sending: String, reason: ForwardGateReason) -> String {
        ([source, sending, reason.code.rawValue] + reason.args).joined(separator: "\u{1E}")
    }
}

// MARK: Reply From default

public enum AccountIdentityDefault {
    /// The reply's From: the account that received the message, first an identity matching one of its recipients,
    /// otherwise that account's primary identity. Never another account's identity.
    public static func replyIdentity(receivedBy account: String, message: MailMessage,
                                     identities: [AccountTagged<SendIdentity>]) -> AccountTagged<SendIdentity>? {
        let mine = identities.filter { $0.accountId == account }
        let recipients = Set((message.toRecipients + message.ccRecipients).map { $0.address.lowercased() })
        return mine.first { recipients.contains($0.value.address.lowercased()) } ?? mine.first
    }
}

// MARK: AI context per account (A5)

public enum AIContextScope {
    /// Keeps only items of the request's own account, and only if that account's AI tier isn't `.off`.
    /// Never returns another account's content, whatever the other account's policy says.
    public static func filter<V>(_ items: [AccountTagged<V>], for account: String,
                                 aiAllowed: (String) -> Bool) -> [AccountTagged<V>] {
        guard aiAllowed(account) else { return [] }
        return items.filter { $0.accountId == account }
    }
}

/// MULTI-ACCOUNT step 6 (A5): the account an AI request runs for, decided from the accounts of the content it starts
/// from (the open message, an All Inboxes selection, a draft). The assistant, its gate and the agent's tools are built
/// from the focused account's session, so content of another account is refused, never sent under the focused
/// account's policy; mixed content is refused (the app asks for a one-account selection).
public enum AIRequestScope {
    /// Requests without a session (fixtures, the DEV token path).
    public static let sessionless = "sessionless"

    public enum Refusal: String, Sendable, Equatable { case mixedAccounts, otherAccount }
    public enum Route: Sendable, Equatable {
        case run(account: String)
        case refuse(Refusal)
    }

    /// - content: the owning account of each item the request starts from (empty: the focused account's own view).
    public static func route(content: [String], focused: String) -> Route {
        let owners = Set(content)
        if owners.count > 1 { return .refuse(.mixedAccounts) }
        if let only = owners.first, only != focused { return .refuse(.otherAccount) }
        return .run(account: focused)
    }
}

// MARK: Mixed lists (A3)

public enum UnifiedRows {
    /// Per-row shielding on a mixed surface: each row is judged by its own account's rule only.
    public static func shielded<V>(_ rows: [AccountTagged<V>], isShielded: (String) -> Bool) -> [(row: AccountTagged<V>, shielded: Bool)] {
        rows.map { ($0, isShielded($0.accountId)) }
    }

    /// Merges per-account result lists (each already filtered by its own policy) by date, newest first. The merge never
    /// changes a row's account tag.
    public static func merge(_ perAccount: [String: [MailMessage]]) -> [AccountTagged<MailMessage>] {
        perAccount.flatMap { acc, msgs in msgs.map { AccountTagged(accountId: acc, value: $0) } }
            .sorted { ($0.value.received, $0.accountId) > ($1.value.received, $1.accountId) }
    }
}

// MARK: Store isolation (ACCOUNTS.md §2)

/// One encrypted `MailStore` per account. Writes name their account and land only in that account's store; an
/// unknown account is an error, never a fallback to another store.
public final class AccountStores: @unchecked Sendable {
    public enum StoreError: Error, Equatable { case unknownAccount(String) }
    private let lock = NSLock()
    private var stores: [String: MailStore] = [:]

    public init() {}

    public func attach(_ store: MailStore, for account: String) { lock.withLock { stores[account] = store } }
    @discardableResult public func detach(_ account: String) -> MailStore? { lock.withLock { stores.removeValue(forKey: account) } }
    public var accounts: [String] { lock.withLock { Array(stores.keys) } }

    public func store(for account: String) throws -> MailStore {
        guard let s = lock.withLock({ stores[account] }) else { throw StoreError.unknownAccount(account) }
        return s
    }

    public func upsert(_ messages: [MailMessage], account: String) throws {
        try store(for: account).upsert(messages: messages)
    }
}
