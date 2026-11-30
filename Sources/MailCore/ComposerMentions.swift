import Foundation

// COMPOSE02: @mentions in the composer body. Typing "@" + a few letters offers people (the recipient autocomplete
// sources, groups left out); picking one writes "@Name" as a mailto: link and adds the person to To unless they're
// already a recipient (To, Cc or Bcc).
//
// Graph (Learn "mention resource type", checked 2026-11-28): the message `mentions` collection (which makes Outlook show "@" and fills the recipient's "mentions me"
// view) exists only on the beta endpoint; niivo sends through v1.0, so mentions go out as the mailto: link in the
// HTML body only (what any client renders). UNVERIFIED whether Exchange derives `mentionsPreview` from the link.

public enum MentionTrigger {
    public static let maxQuery = 40

    /// The "@query" ending `textBeforeCursor`: "@" at the start of the paragraph or after whitespace / an opening
    /// bracket or quote, then letters, digits, `.`, `-`, `_`, `'` and single spaces between words (so "@Anna M"
    /// keeps matching). `a@b` (an address being typed) doesn't trigger. `utf16Length` includes the "@".
    public static func query(_ textBeforeCursor: String) -> (query: String, utf16Length: Int)? {
        guard let at = textBeforeCursor.lastIndex(of: "@") else { return nil }
        if at > textBeforeCursor.startIndex {
            let prev = textBeforeCursor[textBeforeCursor.index(before: at)]
            guard prev.isWhitespace || "([{\"'«“‘".contains(prev) || String(prev) == RichRun.lineBreak else { return nil }
        }
        let q = String(textBeforeCursor[textBeforeCursor.index(after: at)...])
        guard q.count <= maxQuery, !q.hasPrefix(" "), !q.contains("  "),
              q.allSatisfy({ $0.isLetter || $0.isNumber || ".-_' ".contains($0) }) else { return nil }
        // Two words at most ("@First Last"); a trailing space after the second word ends the mention.
        let words = q.split(separator: " ", omittingEmptySubsequences: false)
        guard words.count <= 2 else { return nil }
        return (q.trimmingCharacters(in: .whitespaces), ("@" + q as NSString).length)
    }

    /// Suggestions for the popup: people only (no groups / distribution lists), ranked like the recipient field.
    public static func suggestions(_ q: String, candidates: [RecipientSuggestion], limit: Int = 6) -> [RecipientSuggestion] {
        RecipientRanker.rank(q, candidates: candidates.filter { !$0.isGroup }, limit: limit + 4).filter { !$0.isGroup }.prefix(limit).map { $0 }
    }
}

public enum MentionInsert {
    /// "@Display Name" (or the address when there is no name); "Last, First" becomes "First Last".
    public static func label(_ a: EmailAddress) -> String {
        let n = TemplateVariables.split(a).full
        return "@" + (n.isEmpty ? a.address : n)
    }

    /// The mention as editor content: the link run, then a plain space to continue typing.
    public static func doc(_ a: EmailAddress) -> RichDoc {
        RichDoc([RichBlock(runs: [RichRun(label(a), RichStyle(link: "mailto:" + a.address)), RichRun(" ")])])
    }

    /// To after mentioning `a`: unchanged when `a` is already in To, Cc or Bcc.
    public static func to(adding a: EmailAddress, to: [EmailAddress], cc: [EmailAddress], bcc: [EmailAddress]) -> [EmailAddress] {
        let k = a.address.lowercased()
        guard !k.isEmpty, !(to + cc + bcc).contains(where: { $0.address.lowercased() == k }) else { return to }
        return to + [a]
    }

    /// Mentions in a document: runs that start with "@" and link to mailto: (order kept, one per address).
    public static func mentions(in doc: RichDoc) -> [EmailAddress] {
        var seen = Set<String>(), out: [EmailAddress] = []
        for b in doc.blocks {
            for r in b.runs where r.image == nil && r.text.hasPrefix("@") {
                guard let l = r.style.link, l.lowercased().hasPrefix("mailto:") else { continue }
                let addr = String(l.dropFirst(7))
                if seen.insert(addr.lowercased()).inserted { out.append(EmailAddress(name: String(r.text.dropFirst()), address: addr)) }
            }
        }
        return out
    }
}
