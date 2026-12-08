import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import MailCore
import CalendarCore

// COMPOSE02: @mentions, group expansion, image size on send, writing direction, Edit-menu rule, signature / template
// export + import. Synthetic data only.

@MainActor
func runComposer02Tests() async {
    section("Composer 0.2: mentions, expand group, image size, RTL, emoji rule, signature / template transfer")
    composer02Mentions()
    await composer02Groups()
    composer02Images()
    await composer02SendRace()
    composer02Direction()
    composer02Transfer()
}

// MARK: - Mentions

@MainActor
private func composer02Mentions() {
    check(MentionTrigger.query("Hi @an")?.query == "an" && MentionTrigger.query("Hi @an")?.utf16Length == 3, "mention: '@an' after a space triggers")
    check(MentionTrigger.query("@Anna M")?.query == "Anna M", "mention: two words keep matching")
    check(MentionTrigger.query("@Anna Maria Rossi") == nil, "mention: a third word ends it")
    check(MentionTrigger.query("mail me at bob@cont") == nil, "mention: an address being typed doesn't trigger")
    check(MentionTrigger.query("(@sam")?.query == "sam", "mention: after an opening bracket")
    check(MentionTrigger.query("@an!") == nil && MentionTrigger.query("no at sign") == nil, "mention: punctuation / no @ → none")
    check(MentionTrigger.query("Hi @")?.query == "", "mention: a bare @ is a (still empty) trigger")
    let cands = [RecipientSuggestion(address: "anna@contoso.example", name: "Anna Muster", source: .recent, relevance: 0.9),
                 RecipientSuggestion(address: "analytics@contoso.example", name: "Analytics", source: .group, isGroup: true)]
    let s = MentionTrigger.suggestions("an", candidates: cands)
    check(s.map(\.address) == ["anna@contoso.example"], "mention: suggestions are people only (groups left out)")
    let anna = EmailAddress(name: "Muster, Anna", address: "anna@contoso.example")
    check(MentionInsert.label(anna) == "@Anna Muster", "mention: 'Last, First' is written as @First Last")
    let d = MentionInsert.doc(anna)
    check(d.blocks.count == 1 && d.blocks[0].runs.first?.style.link == "mailto:anna@contoso.example" && d.blocks[0].runs.last?.text == " ",
          "mention: inserted as a mailto: link followed by a plain space")
    check(RichHTML.html(d).contains("<a href=\"mailto:anna@contoso.example\">@Anna Muster</a>"), "mention: goes out as a mailto: link in the HTML")
    let other = EmailAddress(name: "Bob", address: "bob@contoso.example")
    check(MentionInsert.to(adding: anna, to: [other], cc: [], bcc: []).map(\.address) == ["bob@contoso.example", "anna@contoso.example"],
          "mention: the person is added to To")
    check(MentionInsert.to(adding: anna, to: [other], cc: [EmailAddress(name: "", address: "ANNA@contoso.example")], bcc: []).count == 1,
          "mention: already in Cc (case-insensitive) → To unchanged")
    var body = RichDoc.plain("Thanks ")
    body.blocks[0].runs += d.blocks[0].runs
    body.blocks.append(RichBlock(runs: [RichRun("@not a link"), RichRun("@Anna Muster", RichStyle(link: "mailto:anna@contoso.example"))]))
    check(MentionInsert.mentions(in: body).map(\.address) == ["anna@contoso.example"], "mention: scan finds linked mentions once, ignores plain '@'")
}

// MARK: - Expand a group

@MainActor
private func composer02Groups() async {
    let group = EmailAddress(name: "Team", address: "team@contoso.example")
    let two = GroupExpansionPage(members: [ExpandedRecipient(address: EmailAddress(name: "A", address: "a@contoso.example")),
                                           ExpandedRecipient(address: EmailAddress(name: "B", address: "B@contoso.example")),
                                           ExpandedRecipient(address: EmailAddress(name: "Sub", address: "sub@contoso.example"), isGroup: true)])
    if case .replace(let m) = GroupExpansion.plan(group: group, page: two, existing: [EmailAddress(name: "", address: "b@contoso.example")]) {
        check(m.map(\.address.address) == ["a@contoso.example", "sub@contoso.example"] && m.last?.isGroup == true,
              "expand: members replace the group, people already on the draft skipped, nested groups kept as group tokens")
    } else { check(false, "expand: small group replaced") }
    let many = GroupExpansionPage(members: (1...40).map { ExpandedRecipient(address: EmailAddress(name: "", address: "p\($0)@contoso.example")) })
    if case .confirm(let n, _) = GroupExpansion.plan(group: group, page: many, existing: []) { check(n == 40, "expand: more than 25 → confirm first (40)") }
    else { check(false, "expand: large group asks first") }
    if case .replace(let m) = GroupExpansion.plan(group: group, page: many, existing: [], confirmed: true) { check(m.count == 40, "expand: confirmed → replaced") }
    else { check(false, "expand: confirmed replace") }
    if case .keep = GroupExpansion.plan(group: group, page: GroupExpansionPage(members: many.members, truncated: true), existing: []) {
        check(true, "expand: more members than the cap → kept as a group (fail closed)")
    } else { check(false, "expand: truncated keeps") }
    if case .keep(let why) = GroupExpansion.plan(group: group, page: GroupExpansionPage(members: two.members, withoutAddress: 1), existing: []) {
        check(why.contains("without an email address"), "expand: a member without an address → kept, says why")
    } else { check(false, "expand: no-address keeps") }
    if case .keep = GroupExpansion.plan(group: group, page: GroupExpansionPage(members: []), existing: []) { check(true, "expand: no visible members → kept") }
    else { check(false, "expand: empty keeps") }
    let list = [EmailAddress(name: "", address: "x@contoso.example"), group, EmailAddress(name: "", address: "y@contoso.example")]
    check(GroupExpansion.replacing(group, with: [EmailAddress(name: "", address: "a@contoso.example")], in: list).map(\.address)
            == ["x@contoso.example", "a@contoso.example", "y@contoso.example"], "expand: replaced in place, order kept")
    check(GroupExpansion.odataLiteral("o'neil@x.example") == "'o''neil@x.example'", "expand: OData literal escapes quotes")

    // Graph requests (stub): mail → id lookup, members with paging, @odata.type for nested groups, cap.
    MailStub.log = []
    MailStub.handler = { req, _ in
        let u = req.url!
        if u.path.hasSuffix("/groups") { return (200, [:], #"{"value":[{"id":"g1","mail":"team@contoso.example"}]}"#) }
        if u.path.hasSuffix("/groups/g1/members"), (u.query ?? "").contains("skiptoken") {
            return (200, [:], ##"{"value":[{"@odata.type":"#microsoft.graph.group","id":"g2","displayName":"Sub","mail":"sub@contoso.example"},{"@odata.type":"#microsoft.graph.device","id":"d1","displayName":"Printer"}]}"##)
        }
        if u.path.hasSuffix("/groups/g1/members") {
            return (200, [:], ##"{"value":[{"@odata.type":"#microsoft.graph.user","id":"u1","displayName":"Alex","mail":"alex@contoso.example"}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/groups/g1/members?$skiptoken=abc"}"##)
        }
        return (404, [:], #"{"error":{"code":"NotFound"}}"#)
    }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [MailStub.self]
    let svc = GraphGroupsService(readToken: { "r" }, writeToken: { "w" }, session: URLSession(configuration: cfg), claims: ClaimsEpisode(), labelScope: .none)
    do {
        let id = try await svc.groupId(forMail: "team@contoso.example")
        let q = MailStub.log.first?.query.removingPercentEncoding ?? ""
        check(id == "g1" && q.contains("mail eq 'team@contoso.example'"), "expand: group id looked up by mail ($filter mail eq '…')")
        let page = try await svc.expandMembers(groupId: "g1", limit: 500)
        check(page.members.map(\.address.address) == ["alex@contoso.example", "sub@contoso.example"] && page.members[1].isGroup
              && page.withoutAddress == 1 && !page.truncated, "expand: nextLink followed, nested group marked, device counted as no address")
        let capped = try await svc.expandMembers(groupId: "g1", limit: 1)
        check(capped.truncated, "expand: the cap marks the page truncated")
        check(MailStub.log.allSatisfy { $0.method == "GET" }, "expand: read-only requests")
    } catch { check(false, "expand: stub threw \(error)") }
    MailStub.handler = nil
}

// MARK: - Image size on send

private func makeJPEG(width: Int, height: Int, orientation: Int, gps: Bool) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width / 4, height: height / 4))
    let d = NSMutableData()
    let dst = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil)!
    var props: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                  kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "synthetic"]]
    if gps { props[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 47.0, kCGImagePropertyGPSLatitudeRef: "N",
                                                      kCGImagePropertyGPSLongitude: 8.0, kCGImagePropertyGPSLongitudeRef: "E"] }
    CGImageDestinationAddImage(dst, ctx.makeImage()!, props as CFDictionary)
    CGImageDestinationFinalize(dst)
    return d as Data
}

private func imageProps(_ d: Data) -> [CFString: Any] {
    guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return [:] }
    return CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] ?? [:]
}

@MainActor
private func composer02Images() {
    let big = makeJPEG(width: 2000, height: 1000, orientation: 6, gps: true)
    check(imageProps(big)[kCGImagePropertyGPSDictionary] != nil && imageProps(big)[kCGImagePropertyOrientation] as? Int == 6,
          "image: fixture has GPS and orientation 6")
    let a = OutgoingAttachment(name: "photo.jpg", contentType: "image/jpeg", data: big, isInline: true, contentId: "img1@niivo")
    if let s = ComposerImageResize.apply(.small, to: a) {
        let p = imageProps(s.data)
        let w = p[kCGImagePropertyPixelWidth] as? Int ?? 0, h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        check(w == 400 && h == 800, "image: Small → longest edge 800, rotation applied to the pixels (\(w)×\(h))")
        check((p[kCGImagePropertyOrientation] as? Int ?? 1) == 1, "image: written orientation is 1 (not rotated twice)")
        check(p[kCGImagePropertyGPSDictionary] == nil, "image: GPS removed")
        check(s.id != a.id && s.contentId == "img1@niivo" && s.isInline && s.data.count < big.count,
              "image: new id (server copy replaced), same cid, still inline, smaller")
    } else { check(false, "image: Small resized") }
    if let m = ComposerImageResize.apply(.medium, to: a) {
        let p = imageProps(m.data)
        check(p[kCGImagePropertyPixelHeight] as? Int == 1600, "image: Medium → longest edge 1600")
    } else { check(false, "image: Medium resized") }
    if let o = ComposerImageResize.apply(.actual, to: a) {
        let p = imageProps(o.data)
        check(p[kCGImagePropertyGPSDictionary] == nil && p[kCGImagePropertyOrientation] as? Int == 6 && p[kCGImagePropertyPixelWidth] as? Int == 2000,
              "image: Actual size keeps pixels and orientation tag, strips GPS")
    } else { check(false, "image: Actual size with GPS is rewritten without GPS") }
    let clean = OutgoingAttachment(name: "x.jpg", contentType: "image/jpeg", data: makeJPEG(width: 300, height: 200, orientation: 1, gps: false))
    check(ComposerImageResize.apply(.actual, to: clean) == nil && ComposerImageResize.apply(.small, to: clean) == nil,
          "image: small picture without GPS goes out unchanged (never enlarged)")
    let smallGPS = OutgoingAttachment(name: "x.jpg", contentType: "image/jpeg", data: makeJPEG(width: 300, height: 200, orientation: 1, gps: true))
    check(ComposerImageResize.apply(.small, to: smallGPS).map { imageProps($0.data)[kCGImagePropertyGPSDictionary] == nil } == true,
          "image: below the preset but with GPS → GPS still stripped")
    let gif = OutgoingAttachment(name: "a.gif", contentType: "image/gif", data: Data("GIF89a".utf8))
    let pdf = OutgoingAttachment(name: "a.pdf", contentType: "application/pdf", data: Data("%PDF".utf8))
    check(ComposerImageResize.apply(.small, to: gif) == nil && ComposerImageResize.apply(.small, to: pdf) == nil, "image: GIF and non-images untouched")
    check(ComposerImageResize.apply(.small, to: OutgoingAttachment(name: "bad.jpg", contentType: "image/jpeg", data: Data([1, 2, 3]))) == nil,
          "image: unreadable data → unchanged, no crash")
}

// MARK: - Send race: a send never overtakes an attach / resize

@MainActor private final class FakeComposer { var list: [OutgoingAttachment] = []; var sentWith: [OutgoingAttachment]? }

@MainActor
private func composer02SendRace() async {
    func hasGPS(_ a: OutgoingAttachment) -> Bool { imageProps(a.data)[kCGImagePropertyGPSDictionary] != nil }
    func photo() -> OutgoingAttachment {
        OutgoingAttachment(name: "p.jpg", contentType: "image/jpeg", data: makeJPEG(width: 1800, height: 1200, orientation: 1, gps: true))
    }
    func wired(_ size: ImageSendSize) -> (ComposerSaveChain, FakeComposer) {
        let chain = ComposerSaveChain(), c = FakeComposer(), book = ImageSendBook()
        chain.prepare = {   // the app's ImageSizeHub.run, on a plain list
            for a in book.pending(c.list, size: size) {
                if let n = await book.convert(a, size: size), let i = c.list.firstIndex(where: { $0.id == a.id }) { c.list[i] = n }
            }
        }
        return (chain, c)
    }

    // 1. Attach still running when Send is pressed: send (settle, then build the draft) waits for it and sizes it.
    do {
        let (chain, c) = wired(.small)
        var queued = false
        let attach = Task { @MainActor in
            queued = true
            await chain.run { try? await Task.sleep(for: .milliseconds(80)); c.list.append(photo()); return true }
        }
        while !queued { await Task.yield() }
        await chain.settle()   // MailModel.send → editor.waitForSave()
        c.sentWith = c.list    // → c.draft()
        _ = await attach.value
        check(c.sentWith?.count == 1 && c.sentWith?.allSatisfy { !hasGPS($0) } == true
              && c.sentWith.map { imageProps($0[0].data)[kCGImagePropertyPixelWidth] as? Int == 800 } == true,
              "send race: Send during an attach waits for it; the image goes out resized, without GPS")
    }
    // 2. Image attached a moment before Send, its own size pass never scheduled: settle still sizes it.
    do {
        let (chain, c) = wired(.actual)
        c.list = [photo()]
        await chain.settle()
        check(c.list.count == 1 && !hasGPS(c.list[0]) && imageProps(c.list[0].data)[kCGImagePropertyPixelWidth] as? Int == 1800,
              "send race: an image no pass has seen yet is processed before the draft is built (Actual Size: GPS stripped)")
    }
    // 3. An autosave queued behind an attach builds its draft only after the pass too (prepare runs before every job).
    do {
        let (chain, c) = wired(.medium)
        var saved: [OutgoingAttachment] = []
        async let a: Bool = chain.run { try? await Task.sleep(for: .milliseconds(40)); c.list.append(photo()); return true }
        async let s: Bool = chain.run { saved = c.list; return true }
        _ = await (a, s)
        check(saved.count == 1 && !hasGPS(saved[0]), "send race: an autosave never uploads the un-sized image")
        await chain.settle()
        let before = c.list.map(\.id)
        await chain.settle()
        check(c.list.map(\.id) == before, "send race: an already sized image isn't reprocessed (same id, no re-upload)")
    }
}

// MARK: - Writing direction

@MainActor
private func composer02Direction() {
    check(ComposeDirection.firstStrongIsRTL("123 שלום world") == true, "RTL: Hebrew first strong character → right to left")
    check(ComposeDirection.firstStrongIsRTL("Hello مرحبا") == false, "RTL: Latin first → left to right")
    check(ComposeDirection.firstStrongIsRTL("123 😀") == nil, "RTL: no strong character → undecided")
    check(ComposeDirection.auto.resolved(for: "مرحبا") == .rightToLeft && ComposeDirection.auto.resolved(for: "") == .leftToRight, "RTL: automatic follows the content")
    let html = RichHTML.html(RichDoc.plain("Hello"))
    check(ComposeDirection.apply(ComposeDirection.auto.htmlDir(for: "Hello"), toComposeHTML: html) == html, "RTL: left-to-right mail is byte-identical")
    let rtl = ComposeDirection.apply(ComposeDirection.auto.htmlDir(for: "שלום"), toComposeHTML: RichHTML.html(RichDoc.plain("שלום")))
    check(rtl.hasPrefix("<div id=\"niivo-compose\" dir=\"rtl\""), "RTL: automatic + Hebrew → dir=rtl on the composer wrapper")
    check(RichHTML.split(rtl).editable.contains("שלום") && RichHTML.split(rtl).prefix.isEmpty, "RTL: a reopened draft still splits on the wrapper")
    check(ComposeDirection.stated(in: rtl) == .rightToLeft && ComposeDirection.stated(in: html) == nil, "RTL: reopened draft's direction read back")
    let forced = ComposeDirection.apply(ComposeDirection.leftToRight.htmlDir(for: "שלום"), toComposeHTML: html)
    check(forced.contains("dir=\"ltr\"") && ComposeDirection.stated(in: forced) == .leftToRight, "RTL: forced left to right is stated")
    check(ComposeDirection.apply("rtl", toComposeHTML: "<p>x</p>") == "<p>x</p>", "RTL: foreign HTML is left alone")
    check(ComposeDirection.reopened(stated: .rightToLeft, text: "שלום") == .auto && ComposeDirection.reopened(stated: .rightToLeft, text: "Hello") == .rightToLeft
          && ComposeDirection.reopened(stated: nil, text: "שלום") == .auto, "RTL: reopened Automatic stays Automatic; a real override survives")
    let withHistory = "<html><body>" + rtl + "<div id=\"divRplyFwdMsg\">From: x</div><p>old</p></body></html>"
    let carried = DraftCarry.split(withHistory)
    check(carried?.editable.contains("שלום") == true && carried?.carry.suffix.contains("divRplyFwdMsg") == true,
          "RTL: DraftCarry splits an RTL wrapper followed by history")
    check(ComposeEditCommands.enabled(composerEditorFocused: true, contentHidden: false)
          && !ComposeEditCommands.enabled(composerEditorFocused: false, contentHidden: false)
          && !ComposeEditCommands.enabled(composerEditorFocused: true, contentHidden: true),
          "Edit menu: Emoji & Symbols / Text Direction only for a focused composer editor, never while content is hidden")
}

// MARK: - Signature / template export + import

@MainActor
private func composer02Transfer() {
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0, count: 32)
    let sig = MailSignature(name: "Work", html: RichHTML.html(RichDoc([RichBlock(runs: [RichRun("Kind regards"), RichRun("", image: RichImage(cid: "logo@niivo"))])])),
                            images: [SignatureImage(cid: "logo@niivo", name: "logo.png", contentType: "image/png", data: png)])
    let tpl = MailTemplate(name: "Thanks", shortcut: "thx", html: RichHTML.html(RichDoc.plain("Thanks {{firstName}}")))
    var prefs = ComposerPreferences(signatures: [sig]); prefs.newMailDefaults[ComposerPreferences.anyIdentity] = sig.id
    let lib = TemplateLibrary(templates: [tpl])
    do {
        let data = try ComposerLibraryTransfer.encode(ComposerLibraryTransfer.export(prefs, lib))
        let text = String(decoding: data, as: UTF8.self)
        check(text.contains("\"format\" : \"niivo.composer-library\"") && text.contains("\"version\" : 1") && !text.contains("newMailDefaults"),
              "transfer: export has format + version, signatures and templates only (no identity defaults)")
        let file = try ComposerLibraryTransfer.decode(data)
        let again = ComposerLibraryTransfer.merge(file, into: prefs, library: lib)
        check(again.addedSignatures == 0 && again.addedTemplates == 0 && again.skippedDuplicates == 2, "transfer: re-importing the same export adds nothing")
        let fresh = ComposerLibraryTransfer.merge(file, into: ComposerPreferences(), library: TemplateLibrary())
        let s = fresh.preferences.signatures.first
        check(fresh.addedSignatures == 1 && fresh.addedTemplates == 1 && s?.id != sig.id && s?.images.count == 1
              && s?.images.first?.cid != "logo@niivo" && s?.doc.images.first?.cid == s?.images.first?.cid,
              "transfer: import into an empty library — fresh ids, image cids remapped and still referenced")
        check(fresh.library.template(shortcut: "thx")?.doc.plainText == "Thanks {{firstName}}", "transfer: template text and shortcut survive")
    } catch { check(false, "transfer: round trip threw \(error)") }

    func err(_ s: String) -> ComposerLibraryImportError? {
        do { _ = try ComposerLibraryTransfer.decode(Data(s.utf8)); return nil } catch { return error }
    }
    check(err("{\"format\":\"niivo.composer-library\",\"version\":1,\"signatures\":[") == .notJSON, "transfer: truncated JSON refused")
    check(err("{\"format\":\"something-else\",\"version\":1,\"signatures\":[],\"templates\":[]}") == .wrongFormat, "transfer: wrong format refused")
    check(err("{\"format\":\"niivo.composer-library\",\"version\":2,\"signatures\":[],\"templates\":[]}") == .unsupportedVersion(2), "transfer: newer version refused")
    check(err("{\"format\":\"niivo.composer-library\",\"version\":1,\"signatures\":[{\"name\":1}],\"templates\":[]}") != nil, "transfer: wrong field type refused")
    check(err("[1,2,3]") == .notJSON, "transfer: not an object refused")

    let evil = ComposerLibraryFile(signatures: [.init(name: "Evil\u{0007}", html: "<div>Hi<script>alert(1)</script><img src=x onerror=alert(2)><a href=\"javascript:alert(3)\">click</a><img src=\"cid:fake\"><img src=\"data:image/png;base64,iVBORw0KGgo=\"></div>",
                                                      images: [.init(cid: "a", name: "a.png", contentType: "image/png", data: Data("<svg onload=alert(1)>".utf8))])],
                                   templates: [.init(name: "T", shortcut: "thx", html: "<p onclick=\"x()\">Hello <iframe src=\"https://evil.example\"></iframe><img src=\"cid:z\"></p>")])
    let r = ComposerLibraryTransfer.merge(evil, into: ComposerPreferences(), library: lib)
    let sh = r.preferences.signatures.first?.html ?? ""
    check(!sh.lowercased().contains("script") && !sh.contains("onerror") && !sh.contains("javascript:") && !sh.contains("alert") && !sh.contains("<img"),
          "transfer: scripts, handlers, javascript: links, remote / data / unlisted images removed (\(sh))")
    check(r.preferences.signatures.first?.images.isEmpty == true && r.droppedImages == 1, "transfer: an 'image' that isn't one (magic bytes) is dropped")
    check(r.preferences.signatures.first?.name == "Evil", "transfer: control characters stripped from names")
    let th = r.library.templates.last?.html ?? ""
    check(!th.contains("onclick") && !th.contains("iframe") && !th.contains("<img") && th.contains("Hello"), "transfer: template HTML sanitised, no images")
    check(r.clearedShortcuts == ["thx"] && r.library.templates.last?.shortcut == "" && r.library.templates.first?.shortcut == "thx",
          "transfer: a shortcut already in use is left empty on the import, the existing template keeps it")
    check(ComposerLibraryTransfer.sniffImageType(Data([0xFF, 0xD8, 0xFF, 0xE0])) == "image/jpeg"
          && ComposerLibraryTransfer.sniffImageType(Data("GIF89a".utf8)) == "image/gif"
          && ComposerLibraryTransfer.sniffImageType(Data("<svg".utf8)) == nil, "transfer: image types by magic bytes")
    check(ComposerLibraryTransfer.suggestedFileName(now: Date(timeIntervalSince1970: 0)).hasSuffix(".json"), "transfer: suggested file name")
}
