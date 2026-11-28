import Foundation
import Compression
import PDFKit

// MARK: - Attachment text extraction (ATTACH-TEXT)
//
// Turns the bytes of one file attachment into plain text for the on-device keyword index. Input is untrusted (a file
// nobody opened yet), so everything is capped: declared and inflated sizes per zip entry and in total, entry count,
// PDF pages, output length. Bytes stay in memory. Fail closed on anything carrying its own protection: encrypted /
// locked PDFs, non-zip Office files (encrypted OOXML is a CFB container), and any file with an embedded sensitivity
// label (`MSIP_Label_…`, `docMetadata/LabelInfo.xml`) — the file's label can be stricter than its mail's, and only the
// mail's label is known to the gates.

public enum AttachmentTextExtractor {
    /// Largest attachment downloaded / parsed.
    public static let maxFileBytes = 10 * 1024 * 1024
    /// Inflated bytes per zip entry and per file.
    public static let maxEntryBytes = 8 * 1024 * 1024
    public static let maxInflatedTotal = 24 * 1024 * 1024
    public static let maxEntries = 2_000
    public static let maxPDFPages = 50
    /// Output per file (characters).
    public static let maxChars = 24_000

    public enum Kind: String, Sendable { case pdf, docx, xlsx, pptx, text }

    public enum Outcome: Sendable, Equatable {
        case text(String)
        /// Not a supported type (or unknown) — nothing to do.
        case unsupported
        /// Carries its own label / encryption, or is malformed / over a cap: skipped on purpose.
        case refused(String)
    }

    /// The kind to try from name + content type (sender-controlled; the parser checks the bytes again).
    public static func kind(name: String, contentType: String) -> Kind? {
        let ext = (name as NSString).pathExtension.lowercased()
        let ct = contentType.lowercased().split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        switch ext {
        case "pdf": return .pdf
        case "docx", "docm": return .docx
        case "xlsx", "xlsm": return .xlsx
        case "pptx", "pptm": return .pptx
        case "txt", "csv", "md", "log", "tsv": return .text
        default: break
        }
        switch ct {
        case "application/pdf": return .pdf
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": return .docx
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": return .xlsx
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation": return .pptx
        case "text/plain", "text/csv", "text/markdown": return .text
        default: return nil
        }
    }

    /// Worth downloading at all (declared metadata only).
    public static func isCandidate(_ a: AttachmentInfo) -> Bool {
        !a.isInline && a.size > 0 && a.size <= maxFileBytes && kind(name: a.name, contentType: a.contentType) != nil
    }

    public static func extract(_ data: Data, name: String, contentType: String) -> Outcome {
        guard data.count <= maxFileBytes else { return .refused("too large") }
        guard let k = kind(name: name, contentType: contentType) else { return .unsupported }
        if data.range(of: Data("MSIP_Label_".utf8)) != nil { return .refused("embedded label") }
        switch k {
        case .text: return text(data)
        case .pdf: return pdf(data)
        case .docx, .xlsx, .pptx: return ooxml(data, kind: k)
        }
    }

    // MARK: Plain text

    static func text(_ data: Data) -> Outcome {
        let head = data.prefix(maxChars * 4)
        guard !head.contains(0) else { return .refused("binary") }
        guard let s = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return .refused("encoding") }
        return finish(s)
    }

    // MARK: PDF

    static func pdf(_ data: Data) -> Outcome {
        guard data.starts(with: Data("%PDF".utf8)) else { return .refused("not a pdf") }
        guard let doc = PDFDocument(data: data) else { return .refused("malformed") }
        if doc.isEncrypted || doc.isLocked { return .refused("encrypted") }
        var out = ""
        for i in 0..<min(doc.pageCount, maxPDFPages) {
            guard let s = doc.page(at: i)?.string, !s.isEmpty else { continue }
            out += s + "\n"
            if out.count >= maxChars { break }
        }
        return finish(out)
    }

    // MARK: OOXML (docx / xlsx / pptx)

    static func ooxml(_ data: Data, kind: Kind) -> Outcome {
        guard data.starts(with: [0x50, 0x4B, 0x03, 0x04]) else { return .refused("not a zip (encrypted or legacy format)") }
        guard var zip = ZipReader(data) else { return .refused("malformed zip") }
        let names = zip.names
        if names.contains(where: { $0.lowercased().hasPrefix("docmetadata/labelinfo") }) { return .refused("embedded label") }
        if let custom = zip.entry("docProps/custom.xml"), custom.range(of: Data("MSIP_Label_".utf8)) != nil { return .refused("embedded label") }
        var parts: [String]
        switch kind {
        case .docx: parts = ["word/document.xml"]
        case .xlsx: parts = ["xl/sharedStrings.xml"]
        case .pptx: parts = names.filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }.sorted(by: Self.natural)
        default: return .unsupported
        }
        if kind == .xlsx { parts += names.filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }.sorted(by: Self.natural) }
        var out = ""
        for p in parts {
            guard let x = zip.entry(p) else { continue }
            out += XMLText.collect(x, kind: kind) + "\n"
            if out.count >= maxChars || zip.exhausted { break }
        }
        if zip.overCap && out.isEmpty { return .refused("over inflate cap") }
        return finish(out)
    }

    /// slide2 before slide10.
    static func natural(_ a: String, _ b: String) -> Bool { a.compare(b, options: .numeric) == .orderedAscending }

    static func finish(_ s: String) -> Outcome {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n")
        t = t.replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return .text(String(t.prefix(maxChars)))
    }
}

// MARK: - XML text runs

/// Text content of OOXML parts: `w:t` (Word), `a:t` (DrawingML / slides), `t` / inline strings and `v` cell values
/// (Excel; shared-string indices are skipped). Paragraph / row ends become newlines. No external entities.
final class XMLText: NSObject, XMLParserDelegate {
    private var out = ""
    private var capture = false
    private var cellIsSharedRef = false
    private let kind: AttachmentTextExtractor.Kind

    init(kind: AttachmentTextExtractor.Kind) { self.kind = kind }

    static func collect(_ data: Data, kind: AttachmentTextExtractor.Kind) -> String {
        let p = XMLParser(data: data)
        p.shouldResolveExternalEntities = false
        p.shouldProcessNamespaces = false
        let d = XMLText(kind: kind)
        p.delegate = d
        _ = p.parse()
        return d.out
    }

    private func local(_ q: String) -> String { q.split(separator: ":").last.map(String.init) ?? q }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        let n = local(name)
        switch n {
        case "t": capture = true
        case "c": cellIsSharedRef = attributes["t"] == "s"
        case "v": capture = !cellIsSharedRef
        case "tab": out += " "
        case "br": out += "\n"
        default: break
        }
        if out.count >= AttachmentTextExtractor.maxChars { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch local(name) {
        case "t", "v": capture = false
        case "p", "si", "row": out += "\n"
        case "c": out += " "; cellIsSharedRef = false
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if capture { out += string } }
}

// MARK: - Minimal zip reader (central directory; stored + deflate)

/// Reads entry sizes from the central directory (local headers often carry zeros when a data descriptor is used).
/// Inflates with Compression's raw DEFLATE, capped per entry and in total. Not a general unzip: no zip64, no
/// encryption (encrypted entries are refused), no multi-disk.
struct ZipReader {
    struct Entry { var name: String; var method: UInt16; var flags: UInt16; var csize: Int; var usize: Int; var localOffset: Int }
    private let data: Data
    private(set) var entries: [String: Entry] = [:]
    private var inflated = 0
    private(set) var overCap = false
    var exhausted: Bool { inflated >= AttachmentTextExtractor.maxInflatedTotal }
    var names: [String] { Array(entries.keys) }

    init?(_ data: Data) {
        self.data = data
        let n = data.count
        guard n >= 22 else { return nil }
        // End of central directory: last 22 bytes + up to 64 KB comment.
        var eocd = -1
        var i = n - 22
        let floor = max(0, n - 22 - 65_535)
        while i >= floor {
            if u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = Int(u16(eocd + 10)), cdOffset = Int(u32(eocd + 16))
        guard count <= AttachmentTextExtractor.maxEntries, cdOffset < n else { return nil }
        var p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= n, u32(p) == 0x02014b50 else { return nil }
            let flags = u16(p + 8), method = u16(p + 10)
            let csize = Int(u32(p + 20)), usize = Int(u32(p + 24))
            let nlen = Int(u16(p + 28)), xlen = Int(u16(p + 30)), clen = Int(u16(p + 32))
            let local = Int(u32(p + 42))
            guard p + 46 + nlen <= n else { return nil }
            let name = String(decoding: data[data.startIndex + p + 46 ..< data.startIndex + p + 46 + nlen], as: UTF8.self)
            entries[name] = Entry(name: name, method: method, flags: flags, csize: csize, usize: usize, localOffset: local)
            p += 46 + nlen + xlen + clen
        }
    }

    /// Inflated bytes of one entry, nil when missing, encrypted, unsupported or over a cap.
    mutating func entry(_ name: String) -> Data? {
        guard let e = entries[name], e.flags & 0x1 == 0 else { return nil }
        let budget = min(AttachmentTextExtractor.maxEntryBytes, AttachmentTextExtractor.maxInflatedTotal - inflated)
        guard budget > 0 else { overCap = true; return nil }
        if e.usize > budget { overCap = true; return nil }
        let lo = e.localOffset
        guard lo + 30 <= data.count, u32(lo) == 0x04034b50 else { return nil }
        let start = lo + 30 + Int(u16(lo + 26)) + Int(u16(lo + 28))
        guard start >= 0, e.csize >= 0, start + e.csize <= data.count else { return nil }
        let src = data[data.startIndex + start ..< data.startIndex + start + e.csize]
        let out: Data?
        switch e.method {
        case 0: out = e.csize <= budget ? Data(src) : nil
        case 8: out = src.isEmpty ? nil : Self.inflate(Data(src), expected: e.usize, cap: budget)
        default: out = nil
        }
        if let out { inflated += out.count } else { overCap = overCap || e.usize > budget }
        return out
    }

    /// Raw DEFLATE (COMPRESSION_ZLIB is RFC 1951 without the zlib header). Output never exceeds `cap`; a result that
    /// fills the buffer while the directory said it was smaller counts as a lie and is dropped.
    static func inflate(_ src: Data, expected: Int, cap: Int) -> Data? {
        let size = min(cap, max(expected, 1))
        var dst = Data(count: size)
        let written = dst.withUnsafeMutableBytes { d in
            src.withUnsafeBytes { s in
                compression_decode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, size,
                                          s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0, written <= expected else { return nil }
        return dst.prefix(written)
    }

    private func u16(_ o: Int) -> UInt16 {
        let b = data.startIndex + o
        return UInt16(data[b]) | UInt16(data[b + 1]) << 8
    }
    private func u32(_ o: Int) -> UInt32 {
        let b = data.startIndex + o
        return UInt32(data[b]) | UInt32(data[b + 1]) << 8 | UInt32(data[b + 2]) << 16 | UInt32(data[b + 3]) << 24
    }
}
