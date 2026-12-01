import Foundation
import CalendarCore

// READER02 (0.2 reader / message I/O): the decisions behind multi-select .eml export, PDF export, opening .eml files,
// forwarding a message as an attachment, and read receipts. Pure where possible so CoreSelfTest covers them
// (Reader02Tests.swift); the UI is in CompliantCalendar/Reader02Views.swift.
//
// Verified on Microsoft Learn (2026-11-29):
//  * Add attachment (message-post-attachments): an item (contact, event, message) is an `itemAttachment`, < 3 MB.
//    Upload sessions (3–150 MB) are documented for files. Body shape: `{"@odata.type": "#microsoft.graph.itemAttachment",
//    "name": …, "item": {"@odata.type": "microsoft.graph.message", …}}`.
//  * message: `isReadReceiptRequested` (Boolean, updatable on a draft).
//  * Graph has no "send read receipt" action. EWS documents that setting IsRead = true on a message with
//    IsReadReceiptRequested sends a receipt (unless SuppressReadReceipt is used first, which Graph doesn't have).
// UNVERIFIED:
//  * Which message properties Exchange accepts inside the posted item (subject, body, from, to, cc, importance are
//    sent). receivedDateTime / sentDateTime are left out: Learn's itemAttachment examples carry only `@odata.type`,
//    the message "Update" page doesn't list either date as writable, and only the generic "create message" sample
//    shows them — not enough to rely on (a refused property would turn every item into the .eml fallback). A 400 falls back to attaching the original's MIME as `<subject>.eml`.
//  * Whether Graph's PATCH `isRead = true` makes Exchange send the receipt itself (as EWS does). If it does, the
//    "Never send" setting and the labelled/private rule can't be enforced from the client.
//  * The receipt niivo sends is an ordinary mail ("Read: <subject>"), not an RFC 8098 MDN.

public extension MailSync {
    /// READER02: the mail service (full message fetch for Forward as Attachment).
    nonisolated var messageService: MailService { service }
}

// MARK: - Export (.eml, PDF)

public enum EMLExport {
    public struct Item: Sendable {
        public var id: String
        public var mailbox: String
        public var subject: String
        public var policy: ContentPolicy
        public init(id: String, mailbox: String, subject: String, policy: ContentPolicy) {
            self.id = id; self.mailbox = mailbox; self.subject = subject; self.policy = policy
        }
    }

    public struct Plan: Sendable {
        /// Allowed messages with their (safe, unique) file names.
        public var accepted: [(item: Item, fileName: String)]
        /// Messages the gate refused (private, unknown label, encrypted, no EXPORT/EXTRACT, device copy-out off).
        public var refused: Int
    }

    /// One `ReaderGates.saveEML` decision per message. File names never overwrite `existing` (the folder's names).
    /// A refused message's subject is never used (it isn't written anywhere).
    public static func plan(_ items: [Item], deviceCopyOut: Bool, existing: Set<String>) -> Plan {
        let ok = items.filter { ReaderGates.saveEML($0.policy, deviceCopyOut: deviceCopyOut) == nil }
        let names = AttachmentFiles.uniqueNames(ok.map { fileName(subject: $0.subject) }, existing: existing)
        return Plan(accepted: Array(zip(ok, names)).map { (item: $0.0, fileName: $0.1) }, refused: items.count - ok.count)
    }

    public static func fileName(subject: String, ext: String = "eml") -> String {
        let s = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return AttachmentFiles.safeName((s.isEmpty ? "message" : String(s.prefix(100))) + "." + ext)
    }

    /// Toast text after an export run.
    public static func summary(saved: Int, refused: Int, failed: Int) -> String {
        var parts = ["Exported \(saved) message\(saved == 1 ? "" : "s")"]
        if refused > 0 { parts.append("\(refused) not allowed by label or policy") }
        if failed > 0 { parts.append("\(failed) couldn't be downloaded") }
        return parts.joined(separator: " · ")
    }
}

public extension ReaderGates {
    /// Export as PDF: the print gate (label PRINT + device print) plus device copy-out, because the PDF is a file
    /// that leaves the app. Same rights as Print › Save as PDF, never looser.
    static func exportPDF(_ p: ContentPolicy, devicePrint: Bool, deviceCopyOut: Bool) -> String? {
        if let r = print(p, devicePrint: devicePrint) { return r }
        if !deviceCopyOut { return "Saving files is blocked by this Mac's trust policy." }
        return nil
    }
}

// MARK: - Forward as attachment (itemAttachment)

public struct ItemAttachmentSource: Codable, Sendable, Hashable {
    public var messageId: String
    public var mailbox: String
    public init(messageId: String, mailbox: String) { self.messageId = messageId; self.mailbox = mailbox }
}

public enum ForwardAsAttachment {
    /// Why this message can't be attached (nil = allowed). Fails closed: private, unknown label, encrypted, no
    /// FORWARD right, drafts — and labelled mail, because a new message has no label floor yet (it would leave with a
    /// lower label than the message inside it).
    public static func refusal(_ m: MailMessage, policy p: ContentPolicy) -> String? {
        if p.redactDetails || m.isPrivate { return "Private messages can't be attached." }
        if case .unknown = p.labelState { return "This message's label isn't in your synced policy, so it can't be attached." }
        if p.bodyIsProtected || p.rightsSource == .encryptedUnknown { return "Encrypted messages can't be attached yet." }
        if !p.allowForward { return MailActionRights.deniedReason }
        if case .labeled = p.labelState { return "Labelled messages can't be attached yet: the new message wouldn't carry the label." }
        if m.labelId != nil { return "Labelled messages can't be attached yet: the new message wouldn't carry the label." }
        if m.isDraft { return "Drafts can't be attached." }
        return nil
    }

    public static func itemName(_ m: MailMessage) -> String {
        let s = m.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Message" : String(s.prefix(200))
    }

    /// The `item` object (a message) as JSON. `m.body` must be loaded (the caller fetched the full message).
    public static func itemJSON(_ m: MailMessage) -> Data {
        func r(_ e: EmailAddress) -> [String: Any] { ["emailAddress": ["name": e.name, "address": e.address]] }
        var o: [String: Any] = ["@odata.type": "#microsoft.graph.message", "subject": m.subject,
                                "body": ["contentType": m.bodyIsHTML ? "HTML" : "Text", "content": m.body ?? ""],
                                "toRecipients": m.toRecipients.map(r), "ccRecipients": m.ccRecipients.map(r),
                                "importance": m.importance.rawValue]
        if let f = m.from { o["from"] = r(f) }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// The composer chip for a message attached as an item.
    public static func outgoing(_ m: MailMessage, mailbox: String) -> OutgoingAttachment {
        var a = OutgoingAttachment(name: itemName(m), contentType: "message/rfc822", data: itemJSON(m))
        a.itemSource = ItemAttachmentSource(messageId: m.id, mailbox: mailbox)
        return a
    }

    /// The Graph attachment body for an item chip (nil = not an item or unreadable JSON).
    public static func attachmentJSON(_ a: OutgoingAttachment) -> [String: Any]? {
        guard a.isItem, let item = try? JSONSerialization.jsonObject(with: a.data) as? [String: Any] else { return nil }
        return ["@odata.type": "#microsoft.graph.itemAttachment", "name": a.name, "item": item]
    }

    /// Fallback form: the original's MIME as a `.eml` file.
    public static func emlFallback(_ a: OutgoingAttachment, mime: Data) -> OutgoingAttachment {
        OutgoingAttachment(id: a.id, name: EMLExport.fileName(subject: a.name), contentType: "message/rfc822", data: mime)
    }

    /// Row drag payload (newline-separated message ids, `BulkDrag.payload`) → ids, if every line looks like one.
    public static func dragIds(_ s: String) -> [String] {
        let lines = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty, lines.count <= 20,
              lines.allSatisfy({ $0.count >= 8 && $0.count <= 400 && !$0.contains(" ") && !$0.contains("://") }) else { return [] }
        return lines
    }
}

// MARK: - Opened .eml files (untrusted input)

public struct EMLAttachment: Sendable, Identifiable {
    public var id: Int
    public var name: String
    public var contentType: String
    public var data: Data
    /// A nested message (message/rfc822): listed, not saveable from the viewer (its raw bytes aren't kept).
    public var isNestedMessage: Bool
    public var size: Int { data.count }
}

public struct EMLDocument: Sendable {
    public var subject: String
    public var from: String
    public var to: String
    public var cc: String
    public var date: String
    public var html: String?
    public var text: String?
    public var attachments: [EMLAttachment]
    /// cid → image, for `InlineImages.rewrite` (memory only).
    public var inlineParts: [String: InlineImages.Part]
    /// `msip_labels` header, as read.
    public var label: LabelReading
    /// S/MIME envelope (pkcs7-mime) or an rpmsg payload: the body isn't shown.
    public var isEncrypted: Bool
    public var isSigned: Bool
}

public enum EMLReader {
    public static let maxBytes = SMIME.maxBytes

    public enum ReadError: Error, Equatable { case tooLarge, empty, unreadable }

    public static func describe(_ e: Error) -> String {
        switch e as? ReadError {
        case .tooLarge: return "The file is larger than \(maxBytes / 1_048_576) MB, the most niivo opens."
        case .empty: return "The file is empty."
        default:
            if let m = e as? MIME.ParseError, m == .tooManyParts || m == .tooDeep { return "The message has too many or too deeply nested parts." }
            return "The file isn't a readable email message."
        }
    }

    /// Reads a file (call off the main thread). The size is checked before reading. `scope`: the tenant the file's
    /// msip_labels are read against (the signed-in account's; `.none` fails closed).
    public static func read(url: URL, scope: LabelScope) throws -> EMLDocument {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > maxBytes { throw ReadError.tooLarge }
        guard let data = try? Data(contentsOf: url, options: .uncached) else { throw ReadError.unreadable }
        return try parse(data, scope: scope)
    }

    public static func parse(_ data: Data, scope: LabelScope) throws -> EMLDocument {
        if data.count > maxBytes { throw ReadError.tooLarge }
        if data.isEmpty { throw ReadError.empty }
        let root = try MIME.parse(data)
        guard !root.headers.isEmpty else { throw ReadError.unreadable }
        func h(_ n: String) -> String { root.header(n).map(decodeHeader) ?? "" }
        var walker = Walker()
        walker.walk(root, isRoot: true)
        let encrypted = root.type == "application/pkcs7-mime" || root.type == "application/x-pkcs7-mime"
            || walker.sawRPMSG
        return EMLDocument(subject: h("subject"), from: h("from"), to: h("to"), cc: h("cc"), date: displayDate(root.header("date")),
                           html: encrypted ? nil : walker.html, text: encrypted ? nil : walker.text,
                           attachments: walker.attachments, inlineParts: encrypted ? [:] : root.inlineParts(),
                           label: MIPMetadata.read(root.header("msip_labels"), scope: scope), isEncrypted: encrypted,
                           isSigned: root.type == "multipart/signed")
    }

    /// Body vs attachments. multipart/alternative picks its HTML (else text) child; multipart/mixed and related take
    /// the first non-attachment text part as the body; Content-Disposition: attachment, files with a name, nested
    /// messages and everything that isn't text are attachments. A text/html *attachment* is never the body.
    struct Walker {
        var html: String?
        var text: String?
        var attachments: [EMLAttachment] = []
        var sawRPMSG = false
        var bodySet: Bool { html != nil || text != nil }

        static func isAttachment(_ e: MIME.Entity, isRoot: Bool) -> Bool {
            let disp = e.header("content-disposition").map { MIME.splitValue($0).value } ?? ""
            if disp == "attachment" { return true }
            if e.type == "message/rfc822" && !isRoot { return true }
            if !e.type.hasPrefix("text/") && !e.type.hasPrefix("multipart/") { return true }
            if e.filename != nil && disp != "inline" { return true }
            return false
        }

        mutating func add(_ e: MIME.Entity) {
            let nested = e.type == "message/rfc822"
            var name = e.filename ?? ""
            if nested, name.isEmpty { name = (e.children.first?.header("subject").map(EMLReader.decodeHeader) ?? "Message") + ".eml" }
            if name.isEmpty { name = "attachment" }
            name = AttachmentFiles.safeName(EMLReader.decodeHeader(name))
            if e.type.contains("rpmsg") || name.lowercased().hasSuffix(".rpmsg") { sawRPMSG = true }
            // Inline images referenced by cid in a related body aren't listed (Outlook hides them too).
            if e.contentId != nil, InlineImages.isImage(e.type),
               (e.header("content-disposition").map { MIME.splitValue($0).value } ?? "inline") == "inline" { return }
            attachments.append(EMLAttachment(id: attachments.count, name: name, contentType: e.type,
                                             data: nested ? Data() : e.body, isNestedMessage: nested))
        }

        mutating func walk(_ e: MIME.Entity, isRoot: Bool = false) {
            if Self.isAttachment(e, isRoot: isRoot) { add(e); return }
            if e.type == "multipart/alternative" {
                let kids = e.children.filter { !Self.isAttachment($0, isRoot: false) }
                if let pick = kids.last(where: { $0.type == "text/html" || $0.type.hasPrefix("multipart/") }) ?? kids.last(where: { $0.type == "text/plain" }) {
                    if !bodySet { walk(pick) }
                }
                for c in e.children where Self.isAttachment(c, isRoot: false) { add(c) }
                return
            }
            if e.type.hasPrefix("multipart/") {
                if e.type == "multipart/signed" {   // content first; the signature part is listed
                    if let first = e.children.first { walk(first) }
                    for c in e.children.dropFirst() { add(c) }
                    return
                }
                for c in e.children { walk(c) }
                return
            }
            if e.type == "message/rfc822", isRoot, let inner = e.children.first { walk(inner); return }
            guard e.type == "text/plain" || e.type == "text/html" else { add(e); return }
            let s = MIME.text(e.body, charset: e.params["charset"])
            if !bodySet {
                if e.type == "text/html" { html = s } else { text = s }
            } else if e.type == "text/plain" || e.type == "text/html" {
                // A second inline text part (e.g. a footer): appended to the plain body, never as HTML.
                if text != nil { text! += "\n\n" + s } else { add(e) }
            }
        }
    }

    /// RFC 2047 encoded words (`=?utf-8?B?…?=`, `=?iso-8859-1?Q?…?=`); whitespace between adjacent encoded words is
    /// dropped. Undecodable words are kept as they are. Control characters are removed.
    public static func decodeHeader(_ raw: String) -> String {
        guard raw.contains("=?") else { return clean(raw) }
        let pattern = #"=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?="#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return clean(raw) }
        let ns = raw as NSString
        var out = "", last = 0, lastWasWord = false
        for m in re.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let gap = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            if !(lastWasWord && gap.allSatisfy(\.isWhitespace)) { out += gap }
            let cs = ns.substring(with: m.range(at: 1)), enc = ns.substring(with: m.range(at: 2)).lowercased()
            let payload = ns.substring(with: m.range(at: 3))
            var bytes: Data?
            if enc == "b" { bytes = MIME.base64(Array(payload.utf8)[...]) }
            else { bytes = Data(MIME.quotedPrintable(Array(payload.replacingOccurrences(of: "_", with: " ").utf8)[...])) }
            if let b = bytes { out += MIME.text(b, charset: cs.split(separator: "*").first.map(String.init)) }
            else { out += ns.substring(with: m.range) }
            last = m.range.location + m.range.length
            lastWasWord = true
        }
        out += ns.substring(from: last)
        return clean(out)
    }

    static func clean(_ s: String) -> String {
        String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\t" })
            .trimmingCharacters(in: .whitespaces)
    }

    static func displayDate(_ raw: String?) -> String {
        guard let raw else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z"] {
            f.dateFormat = fmt
            let s = raw.replacingOccurrences(of: #"\s*\(.*\)$"#, with: "", options: .regularExpression)
            if let d = f.date(from: s) { return d.formatted(date: .complete, time: .shortened) }
        }
        return clean(raw)
    }

    /// What the viewer may do with this file. The file's own label (msip_labels) runs through the label engine like
    /// synced mail; a label from another tenant, or one not in the synced policy, is `unknown` (nothing shown or
    /// saved); encrypted content is protected. Opened files are never "own mailbox" for receipts or replies.
    public static func policy(_ d: EMLDocument, engine: CachedLabelPolicyEngine?) -> ContentPolicy {
        var p: ContentPolicy
        switch d.label.origin {
        case .foreign?, .foreignProtected?:
            p = MailContentPolicy.failClosed(for: MailMessage(id: "eml", folderId: "", conversationId: "", subject: "", from: nil,
                                                              received: Date(), labelId: "foreign-label"))
        default:
            let m = MailMessage(id: "eml", folderId: "", conversationId: "", subject: "", from: nil, received: Date(), labelId: d.label.labelId)
            p = engine.map { MailContentPolicy.policy(for: m, mailbox: "me", engine: $0) } ?? MailContentPolicy.failClosed(for: m)
        }
        if d.isEncrypted { p.bodyIsProtected = true; p.preventScreenCapture = true }
        return p
    }

    /// May the viewer render the body? Same rule as the reader's extras (`ReaderTools.mayLoad`).
    public static func mayShowBody(_ p: ContentPolicy) -> Bool {
        if p.redactDetails || p.bodyIsProtected { return false }
        if case .unknown = p.labelState { return false }
        return true
    }

    /// Plain text → minimal escaped HTML for the viewer.
    public static func htmlFromText(_ s: String) -> String {
        let e = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return "<pre style=\"white-space:pre-wrap;font:13px -apple-system,sans-serif\">\(e)</pre>"
    }
}

// MARK: - Read receipts

public enum ReadReceiptMode: String, CaseIterable, Sendable, Codable, Identifiable {
    case ask, never, always
    public var id: String { rawValue }
    public var title: String {
        switch self { case .ask: "Always ask"; case .never: "Never send"; case .always: "Always send" }
    }
    public static let defaultsKey = "mail.readReceipts"
}

public enum ReadReceiptAction: Sendable, Equatable { case none, ask, send }

public enum ReadReceipts {
    public static func requestedByHeaders(_ h: [MessageHeader]) -> Bool {
        h.contains { $0.name.caseInsensitiveCompare("Disposition-Notification-To") == .orderedSame && !$0.value.isEmpty }
    }

    /// Labelled, private, protected or unknown-label mail: never answered without asking.
    public static func isSensitive(_ m: MailMessage, policy p: ContentPolicy) -> Bool {
        if m.isPrivate || p.redactDetails || p.bodyIsProtected || m.labelId != nil { return true }
        if case .unlabeled = p.labelState { return false }
        return true
    }

    /// Once per message: only for received mail in the user's own mailbox, never for drafts, Sent Items, the user's
    /// own messages or ones already answered/ignored. "Always send" still asks for sensitive mail.
    public static func decide(requested: Bool, mode: ReadReceiptMode, message m: MailMessage, mailbox: String,
                              policy: ContentPolicy, ownAddresses: Set<String>, inSentOrDrafts: Bool,
                              handled: Bool) -> ReadReceiptAction {
        guard requested, !handled, !m.isDraft, !inSentOrDrafts, mailbox == "me" else { return .none }
        guard let from = m.from?.address.lowercased(), from.contains("@"),
              !ownAddresses.contains(from) else { return .none }
        switch mode {
        case .never: return .none
        case .ask: return .ask
        case .always: return isSensitive(m, policy: policy) ? .ask : .send
        }
    }

    /// The receipt (an ordinary mail to the sender, not an MDN). Sensitive mail: no subject, no recipients named.
    public static func draft(for m: MailMessage, policy: ContentPolicy, readAt: Date, me: String?) -> MailDraft? {
        guard let to = m.from, to.address.contains("@") else { return nil }
        let sensitive = isSensitive(m, policy: policy)
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let sent = (m.sent ?? m.received).formatted(date: .abbreviated, time: .shortened)
        let read = readAt.formatted(date: .abbreviated, time: .shortened)
        let subject = sensitive ? "Read receipt" : "Read: " + m.subject
        var body = "<p>Your message"
        if !sensitive, let me, !me.isEmpty { body += " to \(esc(me))" }
        if !sensitive { body += " “\(esc(m.subject))”" }
        body += ", sent \(esc(sent)), was read on \(esc(read)).</p>"
        return MailDraft(kind: .new, to: [EmailAddress(name: to.name, address: to.address)], subject: subject, bodyHTML: body)
    }
}

/// The label a read receipt goes out with, from the tenant's label policy (same rules as a new message: the policy
/// default when the user can apply it; mandatory labelling with no default, or a default that encrypts → not sent).
public enum ReceiptLabelDecision: Sendable, Equatable {
    case none
    case apply(labelId: String)
    case blocked(String)
}

public extension ReadReceipts {
    static let labelRequiredMessage = "Can't send a read receipt: your organisation requires a label"
    static let labelEncryptsMessage = "Can't send a read receipt: your organisation's default label encrypts, which niivo can't do yet"

    static func label(settings: LabelPolicySettings, tree: LabelTree) -> ReceiptLabelDecision {
        let pick = LabelGate.initialLabel(floorLabelId: nil, settings: settings, tree: tree)
        switch LabelGate.sendBlock(labelId: pick.id, baseline: pick.id, justification: nil, settings: settings, tree: tree) {
        case .labelRequired?: return .blocked(labelRequiredMessage)
        case .encrypts?: return .blocked(labelEncryptsMessage)
        case .justificationNeeded?: return .blocked(labelRequiredMessage)   // can't happen (baseline = pick); fail closed
        case nil: return pick.id.map { .apply(labelId: $0) } ?? .none
        }
    }

    /// `draft(…)` with the label decision applied (`header` = the msip_labels stamp, nil when stamping is off).
    /// nil = don't send (blocked, or no sender).
    static func labelled(_ d: MailDraft?, decision: ReceiptLabelDecision, header: (String) -> String?) -> MailDraft? {
        guard var d else { return nil }
        switch decision {
        case .blocked: return nil
        case .none: return d
        case .apply(let id): d.labelId = id; d.labelHeader = header(id); return d
        }
    }
}

/// Reads a draft's `isReadReceiptRequested` (reopened drafts restore the composer toggle).
public protocol ReadReceiptFlagReading: Sendable {
    func readReceiptRequested(messageId: String, mailbox: String) async throws -> Bool
}

public extension MailSync {
    nonisolated var readReceiptFlags: ReadReceiptFlagReading? { service as? ReadReceiptFlagReading }
}

extension GraphMailService: ReadReceiptFlagReading {
    public func readReceiptRequested(messageId: String, mailbox: String) async throws -> Bool {
        struct R: Decodable { var isReadReceiptRequested: Bool? }
        let r: R = try await get(url("\(p(mailbox))/messages/\(messageId)", ["$select": "isReadReceiptRequested"]), mailbox: mailbox)
        return r.isReadReceiptRequested ?? false
    }
}

extension FixtureMailService: ReadReceiptFlagReading {
    public func readReceiptRequested(messageId: String, mailbox: String) async throws -> Bool { false }
}

/// Message ids already answered or ignored (sealed in the mail store kv, last 2,000 kept).
public struct ReadReceiptLedger: Codable, Sendable, Equatable {
    public static let key = "reader02.receipts.handled"
    public static let keep = 2_000
    public var ids: [String] = []
    public init(ids: [String] = []) { self.ids = ids }
    public func contains(_ id: String) -> Bool { ids.contains(id) }
    public mutating func add(_ id: String) {
        guard !ids.contains(id) else { return }
        ids.append(id)
        if ids.count > Self.keep { ids.removeFirst(ids.count - Self.keep) }
    }
}
