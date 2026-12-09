import Foundation
import CalendarCore

// MARK: - Thread print (0.4): a whole conversation in ONE print document

/// One conversation member as the app hands it to `ThreadPrint.plan`. Built from memory / the encrypted store only.
public struct ThreadPrintMember: Sendable, Hashable {
    public var id: String
    public var received: Date
    /// Every policy known for this message: the header policy and, once its body was read, the policy re-decided from
    /// the full message. The print gate must pass for ALL of them; an empty list is refused (fail closed).
    public var policies: [ContentPolicy]
    public var subject: String
    public var from: String
    public var to: String
    public var date: String
    /// The reader's sanitised body fragment; nil when it isn't in memory or the encrypted store.
    public var bodyHTML: String?

    public init(id: String, received: Date, policies: [ContentPolicy], subject: String, from: String, to: String,
                date: String, bodyHTML: String?) {
        self.id = id; self.received = received; self.policies = policies; self.subject = subject
        self.from = from; self.to = to; self.date = date; self.bodyHTML = bodyHTML
    }
}

/// What may be printed. `.refused` carries only a reason: no subject, sender or body of any member can leak through it.
public enum ThreadPrintPlan: Sendable, Equatable {
    case refused(String)
    case ready(ThreadPrintJob)
}

public struct ThreadPrintJob: Sendable, Equatable {
    /// Oldest first (received, then id).
    public var members: [ThreadPrintMember]
    /// The policy whose markings go on the page: the highest-sensitivity label among the printed messages.
    public var marking: ContentPolicy
    /// Print job title: the conversation's first subject.
    public var title: String

    /// One page document: one header marking, every message's header block + body in order, one footer marking,
    /// one watermark — the single-message builder (`PrintDocument`) with several sections.
    public var html: String {
        let content = members.map {
            "<div class=\"nvp-msg\">" + PrintDocument.section(bodyHTML: $0.bodyHTML ?? "", subject: $0.subject, from: $0.from,
                                                          to: $0.to, date: $0.date) + "</div>"
        }.joined()
        return PrintDocument.page(content: content, headerMarking: marking.headerMarking,
                                  footerMarking: marking.footerMarking, watermark: marking.watermark,
                                  extraCSS: ".nvp-msg+.nvp-msg{border-top:2px solid #555;margin-top:18px;padding-top:12px}")
    }
}

public enum ThreadPrint {
    /// All-or-nothing: if ANY member fails `ReaderGates.print` (private, unknown label, encrypted, no PRINT right, or
    /// the device trust policy), the whole thread is refused with the reason — nothing is printed. A partial printout
    /// would read as the complete conversation and an "omitted" line would still disclose that a restricted message
    /// exists; single-message print stays available for the allowed ones. Every member must also have its body
    /// available locally (no fetches from print).
    public static func plan(_ members: [ThreadPrintMember], devicePrint: Bool) -> ThreadPrintPlan {
        guard !members.isEmpty else { return .refused("There's nothing to print in this conversation.") }
        let total = members.count
        var reasons: [String] = []
        var refused = 0
        for m in members {
            let why = m.policies.isEmpty
                ? "This message's label couldn't be checked."
                : m.policies.lazy.compactMap { ReaderGates.print($0, devicePrint: devicePrint) }.first
            guard let why else { continue }
            refused += 1
            if !reasons.contains(why) { reasons.append(why) }
        }
        if refused > 0 {
            let n = refused == 1 ? "1 of \(total) messages" : "\(refused) of \(total) messages"
            return .refused("This conversation can't be printed: \(n) may not be printed. \(reasons.joined(separator: " ")) Print the other messages one at a time.")
        }
        let missing = members.filter { $0.bodyHTML == nil }.count
        if missing > 0 {
            let n = missing == 1 ? "1 message hasn't" : "\(missing) messages haven't"
            return .refused("\(n) been downloaded to this Mac yet. Choose Expand All, then print again.")
        }
        let ordered = members.sorted { ($0.received, $0.id) < ($1.received, $1.id) }
        return .ready(ThreadPrintJob(members: ordered, marking: highest(members.flatMap(\.policies)),
                                     title: ordered.first?.subject ?? ""))
    }

    /// The highest-sensitivity policy: labelled beats unlabelled; between labels Microsoft's order (priority, then
    /// display order — sub-labels share their parent's priority). Markings are read from the returned policy.
    public static func highest(_ policies: [ContentPolicy]) -> ContentPolicy {
        guard var top = policies.first else { return .open }
        for p in policies.dropFirst() where moreSensitive(p, than: top) { top = p }
        return top
    }

    static func moreSensitive(_ a: ContentPolicy, than b: ContentPolicy) -> Bool {
        switch (a.label, b.label) {
        case (nil, _): return false
        case (.some, nil): return true
        case let (x?, y?): return SensitivityLabel.microsoftOrder(y, x)
        }
    }
}
