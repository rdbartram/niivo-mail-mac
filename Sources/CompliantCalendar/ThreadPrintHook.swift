import SwiftUI
import AppKit
import CalendarCore
import MailCore

// THREAD-PRINT (0.4): print a whole conversation into ONE document (ThreadPrint, MailCore). Every member is gated
// (`ReaderGates.print` on its header policy AND its post-fetch policy); one refusal refuses the thread. Bodies come
// from memory (the pane's reader, loaded cards) or the encrypted store — never fetched here. Output goes through
// ReaderPrint's offscreen WKWebView (JS off, remote loads blocked); nothing is written to disk.

extension ReaderPrint {
    /// ⌘P, the toolbar and a card's ⌘P: the conversation when one is open in the conversation view, else the message.
    static func printCurrent(app: AppModel) {
        guard app.section == .mail, let r = app.mail.reader else { NSSound.beep(); return }
        if ConversationHub.shared.isOpenThread(mail: app.mail) { printThread(r, app: app) } else { print(r, app: app) }
    }

    static func printThread(_ r: ReaderState, app: AppModel) {
        let mail = app.mail, hub = ConversationHub.shared
        let members = r.thread.map { hub.printMember($0, row: r, mail: mail) }
        switch ThreadPrint.plan(members, devicePrint: app.trust.effectivePolicy(forAccount: r.accountId).allowPrint) {
        case .refused(let why):
            mail.toast(MailToast(text: why, symbol: "printer", isError: true)); NSSound.beep()
        case .ready(let job):
            start(html: job.html, title: job.title)
        }
    }
}

extension ConversationHub {
    /// The conversation view is showing a multi-message thread (same test as `replyTarget`).
    func isOpenThread(mail: MailModel) -> Bool {
        guard active, let r = mail.reader else { return false }
        return r.header.conversationId == conversationId && r.thread.count > 1
    }

    /// One member for ThreadPrint: header policy + (when available) the reader re-decided from the full message.
    func printMember(_ m: MailMessage, row r: ReaderState, mail: MailModel) -> ThreadPrintMember {
        let mb = mail.store?.mailbox(forFolder: m.folderId) ?? r.mailbox
        var policies = [mail.policy(for: m, mailbox: mb)]
        var header = m, body: String?
        if let s = state(for: m.id, mail: mail) ?? mail.cachedReader(id: m.id) {
            policies.append(s.policy)
            header = s.header
            if MailThreads.mayFetchBody(s.policy), let rendered = mail.rendered(s) {
                body = InlineImageStore.shared.html(for: s, base: rendered.html)
            }
        }
        return ThreadPrintMember(
            id: m.id, received: m.received, policies: policies, subject: header.subject,
            from: header.from.map { $0.name.isEmpty ? $0.address : "\($0.name) <\($0.address)>" } ?? "",
            to: (header.toRecipients + header.ccRecipients).map(\.display).joined(separator: ", "),
            date: A11yPrefs.shared.regional.dateTime(header.received), bodyHTML: body)
    }
}

extension MailModel {
    /// A reader from the encrypted store only (no network): `standaloneReader`'s re-decision from the full message
    /// (label, rpmsg detection), with the body kept only when that fresh policy allows showing it. nil = not cached.
    func cachedReader(id: String) -> ReaderState? {
        guard let store, let full = try? store.message(id: id), full.body != nil else { return nil }
        let mb = store.mailbox(forFolder: full.folderId)
        let fp = ProtectedContentCoordinator.detectingRPMSG(policy(for: full, mailbox: mb), attachments: full.attachments)
        var r = ReaderState(accountId: session?.accountId, header: full, mailbox: mb, policy: fp)
        if MailThreads.mayFetchBody(fp) { r.body = full.body; r.bodyIsHTML = full.bodyIsHTML }
        return r
    }
}
