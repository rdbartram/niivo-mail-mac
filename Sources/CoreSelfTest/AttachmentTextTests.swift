import Foundation
import Compression
import CryptoKit
import CalendarCore
import MailCore

// ATTACH-TEXT: synthetic files only (hand-built zips / PDF), never real attachments.

/// Zip writer for tests: stored entries, or one deflated entry with a chosen (possibly lying) declared size.
enum TestZip {
    struct E { var name: String; var data: Data; var deflate = false; var declaredSize: Int? = nil }
    static func build(_ entries: [E]) -> Data {
        var out = Data(), cd = Data()
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(truncatingIfNeeded: v).littleEndian) { Data($0) } }
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).littleEndian) { Data($0) } }
        for e in entries {
            let payload = e.deflate ? deflate(e.data) : e.data
            let usize = e.declaredSize ?? e.data.count
            let name = Data(e.name.utf8), off = out.count, method = e.deflate ? 8 : 0
            out += le32(0x04034b50) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0) + le32(0)
            out += le32(payload.count) + le32(usize) + le16(name.count) + le16(0) + name + payload
            cd += le32(0x02014b50) + le16(20) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0) + le32(0)
            cd += le32(payload.count) + le32(usize) + le16(name.count) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(off) + name
        }
        let cdOff = out.count
        out += cd
        out += le32(0x06054b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count) + le32(cd.count) + le32(cdOff) + le16(0)
        return out
    }
    static func deflate(_ d: Data) -> Data {
        var dst = Data(count: d.count + 1024)
        let n = dst.withUnsafeMutableBytes { o in d.withUnsafeBytes { i in
            compression_encode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, d.count + 1024,
                                      i.bindMemory(to: UInt8.self).baseAddress!, d.count, nil, COMPRESSION_ZLIB) } }
        return dst.prefix(n)
    }
    static func docx(_ text: String, extra: [E] = []) -> Data {
        let doc = #"<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>"#
            + text + "</w:t></w:r></w:p><w:p><w:r><w:t>Second paragraph</w:t></w:r></w:p></w:body></w:document>"
        return build([E(name: "[Content_Types].xml", data: Data("<Types/>".utf8)), E(name: "word/document.xml", data: Data(doc.utf8), deflate: true)] + extra)
    }
}

/// Minimal one-page PDF with a Helvetica text line (xref offsets computed).
func testPDF(_ text: String) -> Data {
    let stream = "BT /F1 12 Tf 72 720 Td (\(text)) Tj ET"
    let objs = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
                "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream",
                "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    var s = "%PDF-1.4\n", offs: [Int] = []
    for (i, o) in objs.enumerated() { offs.append(s.utf8.count); s += "\(i + 1) 0 obj\n\(o)\nendobj\n" }
    let x = s.utf8.count
    s += "xref\n0 \(objs.count + 1)\n0000000000 65535 f \n" + offs.map { String(format: "%010d 00000 n \n", $0) }.joined()
    s += "trailer\n<< /Size \(objs.count + 1) /Root 1 0 R >>\nstartxref\n\(x)\n%%EOF\n"
    return Data(s.utf8)
}

final class StubAttachmentSource: AttachmentTextSource, @unchecked Sendable {
    private let lock = NSLock()
    var files: [String: [(AttachmentInfo, Data)]] = [:]
    private var _lists = 0, _downloads: [String] = []
    var listCalls: Int { lock.withLock { _lists } }
    var downloads: [String] { lock.withLock { _downloads } }
    func attachmentLists(ids: [String], mailbox: String) async throws -> AttachmentListBatch {
        lock.withLock {
            _lists += 1
            var b = AttachmentListBatch()
            for id in ids { b.lists[id] = (files[id] ?? []).map(\.0) }
            return b
        }
    }
    func attachmentBytes(messageId: String, attachmentId: String, mailbox: String) async throws -> Data {
        try lock.withLock {
            _downloads.append(attachmentId)
            guard let d = files[messageId]?.first(where: { $0.0.id == attachmentId })?.1 else { throw MailServiceError.notFound }
            return d
        }
    }
}

@MainActor
func runAttachmentTextTests() async {
    section("Attachment text: extraction caps, labelled files, gate, index, deletion")
    // Extraction
    if case .text(let t) = AttachmentTextExtractor.extract(TestZip.docx("Kupferleitung Angebot"), name: "offer.docx", contentType: "") {
        check(t.contains("Kupferleitung Angebot") && t.contains("Second paragraph"), "docx: w:t runs extracted (deflate entry)")
    } else { check(false, "docx: extraction failed") }
    let labelled = TestZip.docx("secret", extra: [TestZip.E(name: "docMetadata/LabelInfo.xml", data: Data("<labelList/>".utf8))])
    check(AttachmentTextExtractor.extract(labelled, name: "l.docx", contentType: "") == .refused("embedded label"), "docx with LabelInfo.xml → refused")
    let custom = TestZip.docx("secret", extra: [TestZip.E(name: "docProps/custom.xml",
                                                          data: Data("<Properties><property name=\"MSIP_Label_x_Enabled\"/></Properties>".utf8), deflate: true)])
    check(AttachmentTextExtractor.extract(custom, name: "c.docx", contentType: "") == .refused("embedded label"), "docx with MSIP custom property → refused")
    let cfb = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) + Data(count: 600)
    if case .refused = AttachmentTextExtractor.extract(cfb, name: "enc.docx", contentType: "") { check(true, "encrypted (CFB) docx → refused") }
    else { check(false, "encrypted (CFB) docx → refused") }
    // Zip bomb: 30 MB of zeros declared as 30 MB → over the per-entry cap; declared as 100 bytes → at most 100 inflated.
    let zeros = Data(count: 30 * 1024 * 1024)
    let bombBig = TestZip.build([TestZip.E(name: "word/document.xml", data: zeros, deflate: true)])
    check(AttachmentTextExtractor.extract(bombBig, name: "b.docx", contentType: "") == .refused("over inflate cap"), "zip bomb (honest size) → refused")
    let bombLie = TestZip.build([TestZip.E(name: "word/document.xml", data: zeros, deflate: true, declaredSize: 100)])
    if case .text(let t) = AttachmentTextExtractor.extract(bombLie, name: "b.docx", contentType: "") { check(t.utf8.count <= 100, "zip bomb (lying size) → bounded by declared size") }
    else { check(true, "zip bomb (lying size) → bounded (dropped)") }
    if case .text(let t) = AttachmentTextExtractor.extract(testPDF("Lieferschein Nummer 4711"), name: "x.pdf", contentType: "application/pdf") {
        check(t.contains("Lieferschein") && t.contains("4711"), "pdf: page text extracted (\(t.prefix(40)))")
    } else { check(false, "pdf: extraction failed") }
    check(AttachmentTextExtractor.extract(Data("%PDF-1.4 /MSIP_Label_abc_Enabled".utf8), name: "x.pdf", contentType: "") == .refused("embedded label"),
          "pdf with MSIP label metadata → refused")
    check(AttachmentTextExtractor.extract(Data("hello".utf8), name: "x.exe", contentType: "application/octet-stream") == .unsupported, "unknown type → unsupported")
    check(!AttachmentTextExtractor.isCandidate(AttachmentInfo(id: "i", name: "a.pdf", contentType: "", size: 20 * 1024 * 1024)), "over 10 MB → not downloaded")
    check(!AttachmentTextExtractor.isCandidate(AttachmentInfo(id: "i", name: "a.pdf", contentType: "", size: 10, isInline: true)), "inline → not downloaded")

    // Prefetch + store
    let general = SensitivityLabel(id: "a1f0c4e2-0000-4000-8000-0000000000c1", name: "General", priority: 1)
    let eng = CachedLabelPolicyEngine(); eng.update(labels: [general], synced: true)
    let now = Date()
    do {
        let store = try MailStore(url: nil, key: SymmetricKey(size: .bits256),
                                  persistPolicy: { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng) })
        try store.upsert(folder: MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
        func msg(_ id: String, _ h: Double, att: Bool) -> MailMessage {
            MailMessage(id: id, folderId: "inbox", conversationId: "c-\(id)", subject: "Subject \(id)", from: nil,
                        received: now.addingTimeInterval(-h * 3600), preview: "preview \(id)", hasAttachments: att)
        }
        try store.upsert(messages: [msg("a1", 1, att: true), msg("a2", 2, att: false), msg("a3", 3, att: true), msg("nob", 4, att: true)])
        for id in ["a1", "a2", "a3"] { _ = try store.putBodyText(messageId: id, text: "body of \(id)") }
        let src = StubAttachmentSource()
        src.files["a1"] = [(AttachmentInfo(id: "f1", name: "Angebot.docx", contentType: "", size: 900), TestZip.docx("Kupferleitung Rabattstaffel")),
                           (AttachmentInfo(id: "f2", name: "logo.png", contentType: "image/png", size: 100), Data([1, 2]))]
        src.files["a3"] = [(AttachmentInfo(id: "f3", name: "geheim.docx", contentType: "", size: 900), labelled)]
        src.files["nob"] = [(AttachmentInfo(id: "f4", name: "x.pdf", contentType: "", size: 900), testPDF("nobody"))]
        let body = BodyPrefetchGate(allowOfflineBodies: true, allowOfflineBodiesForLabelled: false)
        let dev = AttachmentDeviceRules(allowDownload: true, allowCopyOut: false, allowPrint: false, approvedOpenIn: [])
        let f = AttachmentTextPrefetcher(store: store, source: src, sleep: { _ in })

        let blocked = await f.pass(mailboxes: ["me"], gate: AttachmentTextGate(body: body, device: AttachmentDeviceRules(allowDownload: false, allowCopyOut: false, allowPrint: false, approvedOpenIn: [])), windowDays: 30)
        check(src.listCalls == 0 && blocked.examined == 0, "device download policy off → nothing listed or fetched")
        check(((try? store.search("rabattstaffel ")) ?? []).isEmpty, "keyword: attachment-only word not found before extraction")

        let r = await f.pass(mailboxes: ["me"], gate: AttachmentTextGate(body: body, device: dev), windowDays: 30)
        check(src.downloads == ["f1", "f3"], "only supported, body-stored candidates downloaded; png and no-body mail skipped (\(src.downloads))")
        check(r.examined == 3 && r.withText == 1 && r.refusedFiles == 1, "a1 text, a2 marked (no attachments), a3 labelled file refused (\(r))")
        check(((try? store.search("rabattstaffel ")) ?? []).map(\.id) == ["a1"], "keyword: attachment text is indexed")
        var so = SearchEngine.Options(mailbox: "me", limit: 50); so.semantic = false; so.strictPhrases = true; so.match = .natural
        let eng2 = SearchEngine(store: store)
        let ph = eng2.search("\"kupferleitung rabattstaffel\"", so).hits.map(\.id); check(ph == ["a1"], "search engine: phrase matches inside attachment text (\(ph))")
        check(eng2.search("rabattstaffel ", so).hits.map(\.id) == ["a1"], "search engine (natural, as the search box): attachment word found")
        check(((try? store.search("secret ")) ?? []).isEmpty, "labelled file content never indexed")
        check((try store.attachmentText(messageId: "a3")) == "", "labelled-only message marked examined with no text")
        let again = await f.pass(mailboxes: ["me"], gate: AttachmentTextGate(body: body, device: dev), windowDays: 30)
        check(again.examined == 0 && src.downloads.count == 2, "queue converges: second pass does nothing")
        // Reindex keeps the attachment terms
        try store.deleteMessages(ids: ["a1"])
        check(try store.attachmentText(messageId: "a1") == nil && ((try? store.search("rabattstaffel ")) ?? []).isEmpty,
              "deleteMessages drops attachment text and its terms")
        _ = try store.prune(mailbox: "me", before: now)
        check(try store.attachmentTextCount().rows == 0, "prune drops attachment text")
    } catch { check(false, "attachment text test threw \(error)") }
}
