import Foundation
import MailCore

// The read-only checks. Each one asks Graph exactly what the app asks (query strings from MailCore's
// `GraphQueryShapes`) and reports a verdict, the HTTP status and Graph's `error.code`. Output carries counts, schema
// key names and status codes only — never subjects, bodies, addresses, ids, URLs or Graph error messages.

public enum ProbeVerdict: String, Sendable {
    case pass = "PASS", fail = "FAIL", skip = "SKIP"
    /// 401 / 403: token or consent problem — says nothing about the query shape.
    case auth = "AUTH"
}

public struct ProbeOutcome: Sendable {
    public var name: String
    public var verdict: ProbeVerdict
    public var status: Int
    public var code: String?
    public var note: String
    public var line: String {
        let pad = name.padding(toLength: max(name.count, 44), withPad: " ", startingAt: 0)
        let st = status == 0 ? "  -" : "\(status)"
        return "\(verdict.rawValue)  \(pad)  HTTP \(st)  code=\(code ?? "-")\(note.isEmpty ? "" : "  · \(note)")"
    }
}

public struct MailReadProbe: Sendable {
    let client: ProbeClient
    public init(client: ProbeClient) { self.client = client }

    /// Runs every check, in order. Later checks reuse ids found earlier (kept in memory, never printed).
    public func run(deltaWindowDays: Int = 7) async -> [ProbeOutcome] {
        var out: [ProbeOutcome] = []
        func add(_ name: String, _ r: ProbeResponse, pass: Bool, _ note: String = "") {
            let v: ProbeVerdict = r.refused != nil ? .fail : r.isAuth ? .auth : pass ? .pass : .fail
            var n = note
            if let why = r.refused { n = "refused by allow-list: \(why)" } else if r.transportFailed { n = "transport error" }
            out.append(ProbeOutcome(name: name, verdict: v, status: r.status, code: r.errorCode, note: n))
        }
        func skip(_ name: String, _ why: String) { out.append(ProbeOutcome(name: name, verdict: .skip, status: 0, code: nil, note: why)) }

        // 1. Identity. The address is kept for MailTips (to ourselves) and never printed.
        let me = await client.call("GET", ProbeClient.url("me", ["$select": "id,mail,userPrincipalName"]))
        let myAddress = (me.json?["mail"] as? String) ?? (me.json?["userPrincipalName"] as? String)
        add("me", me, pass: me.ok && me.json?["id"] != nil, "address present: \(myAddress?.isEmpty == false)")

        // 2. Inbox folder with the app's folder $select.
        let inbox = await client.call("GET", ProbeClient.url("me/mailFolders/inbox", ["$select": GraphQueryShapes.folderSelect]))
        add("inbox folder $select", inbox, pass: inbox.ok,
            missingNote(keys: GraphQueryShapes.folderSelect, in: inbox.json.map { [$0] } ?? []))

        // 3. Message list: lean list $select + label $expand (GraphMailService list / search page).
        let list = await client.call("GET", ProbeClient.url("me/mailFolders/inbox/messages", [
            "$select": GraphQueryShapes.listSelect, "$expand": GraphQueryShapes.expandLabel, "$top": "25",
        ]))
        let items = list.json?["value"] as? [[String: Any]] ?? []
        let withProps = items.filter { $0["singleValueExtendedProperties"] != nil }.count
        add("list $select + label $expand", list, pass: list.ok && items.allSatisfy { $0["id"] is String },
            "items=\(items.count) withExtProps=\(withProps) " + missingNote(keys: GraphQueryShapes.listSelect, in: items))

        // Find one plain message and one meeting message. Assumption: collections carry `@odata.type` for derived
        // types (#microsoft.graph.eventMessage…). Only ids leave this scope, and only into later request paths.
        var plainId = items.first { !isEventMessage($0) }?["id"] as? String
        var inviteId = items.first(where: isEventMessage)?["id"] as? String
        if inviteId == nil || plainId == nil {
            let more = await client.call("GET", ProbeClient.url("me/messages", ["$select": "id", "$top": "200"]))
            let ids = more.json?["value"] as? [[String: Any]] ?? []
            add("find invite (ids + @odata.type, top 200)", more, pass: more.ok,
                "items=\(ids.count) eventMessages=\(ids.filter(isEventMessage).count)")
            plainId = plainId ?? ids.first { !isEventMessage($0) }?["id"] as? String
            inviteId = inviteId ?? ids.first(where: isEventMessage)?["id"] as? String
        }

        // 4. Reader's lean invite $select — sent for EVERY opened message; a 400 on a plain one turns lean mode off.
        let leanQ = ["$select": GraphQueryShapes.inviteLeanSelect, "$expand": GraphQueryShapes.inviteLeanExpand]
        let utc = [#"outlook.timezone="UTC""#]
        if let id = plainId {
            let r = await client.call("GET", ProbeClient.url("me/messages/\(ProbeClient.seg(id))", leanQ), prefer: utc)
            add("lean invite $select on a plain message", r, pass: r.ok,
                "headers=\(count(r.json?["internetMessageHeaders"])) event=\(r.json?["event"] != nil)")
        } else { skip("lean invite $select on a plain message", "no plain message found") }

        if let id = inviteId {
            let r = await client.call("GET", ProbeClient.url("me/messages/\(ProbeClient.seg(id))", leanQ), prefer: utc)
            let ev = r.json?["event"] as? [String: Any]
            let lean = GraphQueryShapes.inviteLeanSelect.split(separator: ",").map(String.init)
                .filter { $0.hasPrefix("microsoft.graph.eventMessage/") }
                .map { String($0.dropFirst("microsoft.graph.eventMessage/".count)) }
            let missingLean = lean.filter { r.json?[$0] == nil }
            add("lean invite $select on an invite", r, pass: r.ok && ev != nil,
                "event=\(ev != nil) missingCastProps=[\(missingLean.joined(separator: ","))] "
                    + missingNote(keys: GraphQueryShapes.inviteEventSelect, in: ev.map { [$0] } ?? [], label: "missingEventKeys"))
            // 5. Documented fallback form.
            let d = await client.call("GET", ProbeClient.url("me/messages/\(ProbeClient.seg(id))",
                                                             ["$expand": GraphQueryShapes.inviteDocumentedExpand]), prefer: utc)
            add("documented eventMessage/event $expand", d, pass: d.ok && d.json?["event"] is [String: Any],
                "event=\(d.json?["event"] is [String: Any])")
        } else {
            skip("lean invite $select on an invite", "no meeting message in the sampled mail")
            skip("documented eventMessage/event $expand", "no meeting message in the sampled mail")
        }

        // 6. Headers (reader fallback, header viewer, list-header prefetch shape as a single GET — the app batches it).
        if let id = plainId {
            let p = "me/messages/\(ProbeClient.seg(id))"
            let h = await client.call("GET", ProbeClient.url(p, ["$select": GraphQueryShapes.headersSelect]))
            add("internetMessageHeaders + isReadReceiptRequested", h, pass: h.ok && h.json?["internetMessageHeaders"] != nil,
                "headers=\(count(h.json?["internetMessageHeaders"])) receiptFlag=\(h.json?["isReadReceiptRequested"] != nil)")
            let lh = await client.call("GET", ProbeClient.url(p, ["$select": "id,internetMessageHeaders",
                                                                    "$expand": GraphQueryShapes.expandLabel]))
            add("list-header shape (single GET, app uses $batch)", lh, pass: lh.ok,
                "headers=\(count(lh.json?["internetMessageHeaders"])) extProps=\(lh.json?["singleValueExtendedProperties"] != nil)")
        } else {
            skip("internetMessageHeaders + isReadReceiptRequested", "no plain message found")
            skip("list-header shape (single GET, app uses $batch)", "no plain message found")
        }

        // 7. Delta with the app's $select + receivedDateTime filter, first page only.
        let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(deltaWindowDays) * 86400))
        let delta = await client.call("GET", ProbeClient.url("me/mailFolders/inbox/messages/delta", [
            "$select": GraphQueryShapes.listSelect, "$filter": "receivedDateTime ge \(since)",
        ]), prefer: ["odata.maxpagesize=10"])
        let dv = delta.json?["value"] as? [[String: Any]] ?? []
        let partial = dv.filter { $0["@removed"] == nil && $0["receivedDateTime"] == nil && $0["sentDateTime"] == nil }.count
        add("delta $select + $filter (1 page)", delta, pass: delta.ok,
            "items=\(dv.count) partial=\(partial) removed=\(dv.filter { $0["@removed"] != nil }.count) "
                + "next=\(delta.json?["@odata.nextLink"] != nil) deltaLink=\(delta.json?["@odata.deltaLink"] != nil)")

        // 8. MailTips — POST, but a read-only query (nothing is sent). Asked about our own address only.
        if let a = myAddress, !a.isEmpty, let body = try? JSONSerialization.data(withJSONObject: MailTipsRequest.body([a]),
                                                                                    options: [.sortedKeys]) {
            let r = await client.call("POST", ProbeClient.url("me/getMailTips"), body: body)
            let tips = r.json?["value"] as? [[String: Any]] ?? []
            let keys = tips.first.map { Array($0.keys).filter { !$0.hasPrefix("@") }.sorted() } ?? []
            add("getMailTips (POST, read-only)", r, pass: r.ok && !tips.isEmpty,
                "tips=\(tips.count) fields=[\(keys.joined(separator: ","))]")
        } else { skip("getMailTips (POST, read-only)", "no own address from /me") }

        // 9. Capability / settings reads.
        let ov = await client.call("GET", ProbeClient.url("me/inferenceClassification/overrides"))
        add("inferenceClassification overrides (capability)", ov, pass: ov.ok, "count=\(count(ov.json?["value"]))")
        let sf = await client.call("GET", ProbeClient.url("me/mailFolders/searchfolders/childFolders", ["$top": "100"]))
        add("search folders list", sf, pass: sf.ok, "count=\(count(sf.json?["value"])) next=\(sf.json?["@odata.nextLink"] != nil)")
        let rs = await client.call("GET", ProbeClient.url("me/mailboxSettings", ["$select": GraphQueryShapes.regionalSelect]))
        add("mailboxSettings regional format", rs, pass: rs.ok,
            missingNote(keys: GraphQueryShapes.regionalSelect, in: rs.json.map { [$0] } ?? []))
        let ar = await client.call("GET", ProbeClient.url("me/mailboxSettings", ["$select": GraphQueryShapes.automaticRepliesSelect]))
        add("mailboxSettings automaticRepliesSetting", ar, pass: ar.ok && ar.json?["automaticRepliesSetting"] != nil)
        let cat = await client.call("GET", ProbeClient.url("me/outlook/masterCategories"))
        add("masterCategories list", cat, pass: cat.ok, "count=\(count(cat.json?["value"]))")
        let arch = await client.call("GET", ProbeClient.url("me/mailFolders/archive", ["$select": GraphQueryShapes.folderSelect]))
        add("well-known archive folder (capability)", arch, pass: arch.ok, "not proof of an online archive mailbox")
        let men = await client.call("GET", ProbeClient.url("me/messages", [
            "$filter": GraphQueryShapes.mentionsFilter, "$select": "id", "$top": "5",
        ], beta: true))
        add("beta mentionsPreview/isMentioned filter", men, pass: men.ok, "count=\(count(men.json?["value"]))")
        return out
    }

    func isEventMessage(_ m: [String: Any]) -> Bool {
        (m["@odata.type"] as? String)?.lowercased().contains("eventmessage") == true
    }
    func count(_ v: Any?) -> Int { (v as? [Any])?.count ?? 0 }
    /// Selected keys absent from every object (schema names only).
    func missingNote(keys: String, in objs: [[String: Any]], label: String = "missing") -> String {
        guard !objs.isEmpty else { return "" }
        let ks = keys.split(separator: ",").map(String.init)
        let missing = ks.filter { k in !objs.contains { $0[k] != nil } }
        return "\(label)=[\(missing.joined(separator: ","))]"
    }

    public static func render(_ outcomes: [ProbeOutcome]) -> [String] {
        var lines = outcomes.map(\.line)
        let n = { (v: ProbeVerdict) in outcomes.filter { $0.verdict == v }.count }
        lines.append("")
        lines.append("\(n(.pass)) pass, \(n(.fail)) fail, \(n(.skip)) skip, \(n(.auth)) auth (401/403: token or consent, not a shape verdict)")
        return lines
    }
}
