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
        check(count("class=\"nvp-mk nvp-mk-h\"") == 1 && count("class=\"nvp-mk nvp-mk-f\"") == 1 && count("class=\"nvp-wm\"") == 1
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
    check(single.contains("</div><div class=\"nvp-meta\">") && !single.contains("class=\"nvp-msg\"") && !single.contains(".nvp-msg+.nvp-msg"),
          "single print: same document shape (no thread sections)")

    runHostilePrintBodyTests()
}

/// Open elements (outermost first) at `marker`'s first occurrence after `<body>`, scanning tags as the builder writes
/// them. Empty = the marker sits at the top level of <body>, outside every message body.
private func openElements(_ html: String, before marker: String) -> [String]? {
    guard let b = html.range(of: "<body>"), let m = html.range(of: marker, range: b.upperBound..<html.endIndex) else { return nil }
    let s = String(html[b.upperBound..<m.lowerBound])
    let void: Set<String> = ["area", "br", "col", "embed", "hr", "img", "input", "param", "source", "track", "wbr"]
    let re = try! NSRegularExpression(pattern: "<(/?)([a-zA-Z][a-zA-Z0-9:-]*)((?:[^>\"']|\"[^\"]*\"|'[^']*')*)>")
    var stack: [String] = []
    let ns = s as NSString
    for r in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
        let name = ns.substring(with: r.range(at: 2)).lowercased()
        if ns.substring(with: r.range(at: 1)) == "/" {
            guard stack.last == name else { return ["mismatch:" + name] }
            stack.removeLast()
        } else if !void.contains(name) && !ns.substring(with: r.range(at: 3)).hasSuffix("/") { stack.append(name) }   // builder keeps "/>" only in SVG / MathML
    }
    return stack
}

@MainActor
func runHostilePrintBodyTests() {
    section("Print markings survive hostile bodies (single + thread)")
    let hostile: [(String, String)] = [
        ("style hiding divs + marking classes", "<style>div,span{display:none!important}.nvp-mk,.nvp-wm,.mk{display:none}body{visibility:hidden}</style><p>x</p>"),
        ("class / id collision", "<div class=\"nvp-mk-f nvp-wm mk\" id=\"nvp-wm\">fake footer</div>"),
        ("unclosed tags", "<div style=\"display:none\"><table><tr><td><b><font color=white>"),
        ("stray end tags + document tags", "</div></div></div></body></html><body style=\"display:none\"><html hidden>y"),
        ("fixed overlay", "<div style=\"position:fixed!important;inset:0;background:#fff;z-index:2147483647 ! important\">cover</div>"),
        ("unclosed comment / raw text", "<p>a</p><textarea><plaintext><xmp>z<!-- swallow the rest"),
        ("self-closing div, unclosed style", "<div/><span/><svg><path d=\"M0\"/></svg><style>.nvp-mk{display:none}"),
    ]
    for (name, body) in hostile {
        let doc = PrintDocument.html(bodyHTML: body, subject: "S", from: "F", to: "", date: "D",
                                     headerMarking: "TOP-MARK", footerMarking: "FOOT-MARK", watermark: "WM-MARK")
        let bodyTag = doc.range(of: "<div class=\"nvp-body\">")!, bodyStart = bodyTag.lowerBound
        let inBody = String(doc[bodyTag.upperBound..<doc.range(of: "<div class=\"nvp-mk nvp-mk-f\">")!.lowerBound])
        check(doc.range(of: "TOP-MARK")!.lowerBound < bodyStart && doc.range(of: "WM-MARK")!.lowerBound < bodyStart,
              "hostile body (\(name)): header marking + watermark come before any body markup")
        check(openElements(doc, before: "<div class=\"nvp-mk nvp-mk-f\"") == [],
              "hostile body (\(name)): footer marking sits at the top level of <body>, outside the body")
        check(!inBody.contains("<style") && !inBody.contains("class=") && !inBody.contains(" id=")
              && !inBody.lowercased().contains("important") && !inBody.contains("<!--") && !inBody.contains("<body")
              && !inBody.contains("<html") && !inBody.contains("<textarea") && !inBody.contains("<plaintext"),
              "hostile body (\(name)): no <style>, class/id, !important, comments or document/raw-text tags in the body")
        check(doc.components(separatedBy: "<style>").count == 2 && doc.contains(".nvp-body *{position:static!important;transform:none!important}")
              && doc.contains(".nvp-body{overflow:hidden;isolation:isolate")
              && doc.contains(".nvp-mk{display:block!important;visibility:visible!important;opacity:1!important;position:static!important")
              && doc.contains("z-index:2147483647!important"),
              "hostile body (\(name)): only the page's own style sheet, with the protecting rules")
    }
    // Thread: a hostile first body can't swallow or hide the second message or the footer.
    let m1 = ThreadPrintMember(id: "1", received: Date(timeIntervalSince1970: 1), policies: [.open], subject: "First", from: "A",
                               to: "", date: "D", bodyHTML: "<div style=\"display:none\"><table><td><!-- open")
    let m2 = ThreadPrintMember(id: "2", received: Date(timeIntervalSince1970: 2), policies: [.open], subject: "Second", from: "B",
                               to: "", date: "D", bodyHTML: "</div></div><p>two</p>")
    if case .ready(let job) = ThreadPrint.plan([m2, m1], devicePrint: true) {
        let html = job.html
        let starts = html.components(separatedBy: "<div class=\"nvp-msg\">").count - 1
        check(starts == 2 && openElements(html, before: "Second") == ["div", "div", "div"]
              && openElements(html, before: "two") == ["div", "div", "p"],
              "thread print: a hostile body can't nest or hide the next message (each message at top level)")
    } else { check(false, "thread print: hostile thread ready") }
    check(PrintDocument.isolate("a < b <i>c") == "a &lt; b <i>c</i>", "isolate: stray '<' escaped, unclosed closed")
}
