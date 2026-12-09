import Foundation
import CalendarCore
import MailCore

/// THREAD-PRINT (0.4): ordering, per-message gating (all-or-nothing), highest label marking, no leak on refusal.
@MainActor
func runThreadPrintTests() {
    section("Thread print (0.4): one document, gated per message")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func label(_ id: String, _ priority: Int, order: Int, header: String) -> SensitivityLabel {
        SensitivityLabel(id: id, name: id, tooltip: nil, hexColor: nil, priority: priority, isActive: true,
                         hasProtection: false, headerText: header, footerText: "F-\(header)", watermarkText: "W-\(header)",
                         displayOrder: order)
    }
    func labelled(_ l: SensitivityLabel) -> ContentPolicy {
        var p = ContentPolicy.open
        p.labelState = .labeled(l); p.headerMarking = l.headerText; p.footerMarking = l.footerText; p.watermark = l.watermarkText
        return p
    }
    let low = labelled(label("general", 1, order: 1, header: "GENERAL"))
    let high = labelled(label("secret", 5, order: 5, header: "SECRET"))
    func member(_ id: String, _ dt: TimeInterval, _ p: ContentPolicy, body: String? = "<p>body-%</p>") -> ThreadPrintMember {
        ThreadPrintMember(id: id, received: t0.addingTimeInterval(dt), policies: [p], subject: "Subj-\(id)",
                          from: "From-\(id)", to: "", date: "D", bodyHTML: body?.replacingOccurrences(of: "%", with: id))
    }

    // Order + marking: chronological regardless of input order; the highest label's markings, once each.
    let plan = ThreadPrint.plan([member("c", 300, low), member("a", 100, .open), member("b", 200, high)], devicePrint: true)
    if case .ready(let job) = plan {
        check(job.members.map(\.id) == ["a", "b", "c"] && job.title == "Subj-a", "thread print: oldest first, title = first subject")
        let html = job.html
        let ia = html.range(of: "Subj-a")!.lowerBound, ib = html.range(of: "Subj-b")!.lowerBound, ic = html.range(of: "Subj-c")!.lowerBound
        check(ia < ib && ib < ic && html.contains("body-a") && html.contains("body-b") && html.contains("body-c"),
              "thread print: every message's header + body in one document, in order")
        check(job.marking.headerMarking == "SECRET", "thread print: marking = highest-sensitivity label among printed messages")
        func count(_ s: String) -> Int { html.components(separatedBy: s).count - 1 }
        check(count("class=\"mk mk-h\"") == 1 && count("class=\"mk mk-f\"") == 1 && count("class=\"wm\"") == 1
              && html.contains("mk-h\">SECRET") && html.contains("mk-f\">F-SECRET") && html.contains("W-SECRET")
              && !html.contains("GENERAL"), "thread print: one header, one footer, one watermark — the highest label's")
        check(count("Subj-a") == 1 && count("Subj-b") == 1 && count("Subj-c") == 1, "thread print: each subject once")
        check(html.contains("script-src 'none'") && !html.contains("img-src *"), "thread print: same locked-down CSP as single print")
    } else { check(false, "thread print: allowed thread is ready") }

    // Sub-labels share their parent's priority: Microsoft order (display order) breaks the tie.
    let parent = labelled(label("parent", 3, order: 3, header: "PARENT"))
    let child = labelled(label("child", 3, order: 4, header: "CHILD"))
    check(ThreadPrint.highest([child, parent, .open]).headerMarking == "CHILD"
          && ThreadPrint.highest([.open, parent, child]).headerMarking == "CHILD", "thread print: equal priority → later in Microsoft order wins")
    check(ThreadPrint.highest([.open, .open]).label == nil, "thread print: unlabelled thread → no marking")

    // All-or-nothing: each refusal cause on ONE member refuses the whole thread; the reason never names a member.
    var noPrint = low; noPrint.rights = [.view, .extract, .export]
    var priv = ContentPolicy.open; priv.redactDetails = true
    var unknown = ContentPolicy.open; unknown.labelState = .unknown(id: "nope")
    var prot = ContentPolicy.open; prot.bodyIsProtected = true
    for (name, bad) in [("no PRINT right", noPrint), ("private", priv), ("unknown label", unknown), ("encrypted", prot)] {
        let p = ThreadPrint.plan([member("a", 100, .open), member("x", 200, bad, body: "<p>secret-body</p>"), member("c", 300, low)],
                                 devicePrint: true)
        if case .refused(let why) = p {
            check(why.contains("1 of 3") && !why.contains("Subj-") && !why.contains("secret-body") && !why.contains("From-"),
                  "thread print: \(name) on one member refuses the thread, reason leaks no subject/body")
        } else { check(false, "thread print: \(name) on one member refuses the thread") }
    }
    if case .refused(let why) = ThreadPrint.plan([member("a", 100, .open), member("b", 200, low)], devicePrint: false) {
        check(why.contains("2 of 2") && why.contains("trust policy"), "thread print: device trust policy refuses the thread")
    } else { check(false, "thread print: device trust policy refuses the thread") }
    // A header policy that allows but a re-decided (full message) policy that doesn't → refused.
    var both = member("b", 200, .open); both.policies = [.open, unknown]
    func refused(_ p: ThreadPrintPlan) -> Bool { if case .refused = p { return true }; return false }
    check(refused(ThreadPrint.plan([member("a", 100, .open), both], devicePrint: true)),
          "thread print: gate applies to every known policy of a member")
    var none = member("b", 200, .open); none.policies = []
    if case .refused = ThreadPrint.plan([member("a", 100, .open), none], devicePrint: true) {
        check(true, "thread print: member without a policy refused (fail closed)")
    } else { check(false, "thread print: member without a policy refused (fail closed)") }

    // Bodies only from memory / the encrypted store: a missing body refuses (no fetch from print).
    if case .refused(let why) = ThreadPrint.plan([member("a", 100, .open), member("b", 200, .open, body: nil)], devicePrint: true) {
        check(why.contains("1 message hasn't") && !why.contains("Subj-"), "thread print: a body not on this Mac refuses, no fetch")
    } else { check(false, "thread print: a body not on this Mac refuses") }
    check(refused(ThreadPrint.plan([], devicePrint: true)), "thread print: empty thread refused")

    // Single-message print is the same builder, unchanged.
    let single = PrintDocument.html(bodyHTML: "<p>b</p>", subject: "S", from: "F", to: "", date: "D",
                                    headerMarking: "H", footerMarking: "FT", watermark: "W")
    check(single.contains("</div><div class=\"meta\">") && !single.contains("class=\"msg\"") && !single.contains(".msg+.msg"),
          "single print: same document shape (no thread sections)")
}
