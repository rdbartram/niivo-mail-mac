import Foundation
import Security

// S/MIME signed mail: Graph hands a signed message over as one `smime.p7m` attachment holding the original MIME
// (clear-signed) or a CMS blob (opaque-signed). We parse it, verify the signature with CMSDecoder, and pull out the
// inline images the HTML body refers to. Pure and synchronous: run it off the main thread. All input is untrusted.

public enum SMIME {
    public static let maxBytes = 25 * 1024 * 1024
    public static let maxParts = 200
    public static let maxDepth = 8

    public enum Status: Sendable, Hashable {
        /// Signature valid, certificate trusted on this Mac, signer address = From.
        case verified
        /// Signature broken, or signed by someone other than the sender.
        case invalid(String)
        /// Signature intact but the certificate isn't trusted.
        case untrusted(String)
        case notSigned
        /// S/MIME encrypted: nothing we can open.
        case encrypted
        /// Looked like S/MIME but couldn't be parsed; never shown as verified.
        case unreadable(String)
    }

    public struct Result: Sendable, Hashable {
        public var status: Status
        public var signerEmail: String?
        /// Certificate subject summary (usually the signer's name).
        public var signerName: String?
        /// Normalised cid → image, ready for `InlineImages.rewrite`.
        public var inlineParts: [String: InlineImages.Part]
        public var htmlBody: String?
        /// text/plain of the signed content (when there's no HTML part).
        public var textBody: String?
        public var isVerified: Bool { status == .verified }
        public init(status: Status, signerEmail: String? = nil, signerName: String? = nil,
                    inlineParts: [String: InlineImages.Part] = [:], htmlBody: String? = nil, textBody: String? = nil) {
            self.status = status; self.signerEmail = signerEmail; self.signerName = signerName
            self.inlineParts = inlineParts; self.htmlBody = htmlBody; self.textBody = textBody
        }
    }

    private static let containerTypes: Set<String> = ["application/pkcs7-mime", "application/x-pkcs7-mime", "multipart/signed"]

    /// The attachment Graph uses to carry a signed (or encrypted) message.
    public static func isContainer(_ a: AttachmentInfo) -> Bool {
        if a.name.trimmingCharacters(in: .whitespaces).lowercased() == "smime.p7m" { return true }
        return containerTypes.contains(MIME.splitValue(a.contentType).value)
    }

    /// File attachments to show: not inline, and no S/MIME container unless it's the only way to the content.
    public static func files(_ list: [AttachmentInfo], keepContainers: Bool = false) -> [AttachmentInfo] {
        list.filter { !$0.isInline && (keepContainers || !isContainer($0)) }
    }

    /// Parses and verifies a container's bytes. `from` is the message's From address; `date` the time to check the
    /// certificate at (server receipt time); `anchors` replace the system trust store (tests).
    public static func analyse(_ data: Data, from: String?, contentType: String? = nil, at date: Date? = nil,
                               anchors: [SecCertificate]? = nil) -> Result {
        guard data.count <= maxBytes else { return Result(status: .unreadable("The signed message is too large to check")) }
        var bytes = [UInt8](data)
        let first = bytes.first { !MIME.isSpace($0) }
        if first != 0x30, first != nil, MIME.looksBase64(bytes), let d = MIME.base64(bytes[...]), d.first == 0x30 { bytes = [UInt8](d) }
        if bytes.first == 0x30 { return opaque(Data(bytes), from: from, date: date, anchors: anchors, depth: 0) }
        let root: MIME.Entity
        do { root = try MIME.parse(bytes, fallbackType: contentType) } catch { return Result(status: .unreadable(MIME.describe(error))) }
        return analyse(entity: root, from: from, date: date, anchors: anchors)
    }

    private static func analyse(entity root: MIME.Entity, from: String?, date: Date?, anchors: [SecCertificate]?) -> Result {
        // Only the root counts: a signed message nested inside (forwarded, wrapped) says nothing about this one.
        guard root.isSignedMultipart || root.isPKCS7 else { return Result(status: .notSigned) }
        let node = root
        if node.isPKCS7 {
            if (node.params["smime-type"] ?? "").lowercased().contains("enveloped") { return Result(status: .encrypted) }
            return opaque(node.body, from: from, date: date, anchors: anchors, depth: 1)
        }
        let content = node.children[0], sig = node.children[1]
        guard sig.type.hasSuffix("pkcs7-signature"), let signed = node.signedContent else {
            return Result(status: .unreadable("The signature part is missing"))
        }
        // Canonical CRLF first (what the signer hashed); the raw bytes as a fallback for odd senders.
        var v = verify(cms: sig.body, detached: MIME.crlf(signed), from: from, date: date, anchors: anchors)
        if case .invalid = v.status, MIME.crlf(signed) != signed {
            let raw = verify(cms: sig.body, detached: signed, from: from, date: date, anchors: anchors)
            if raw.status != v.status, raw.signatureOK { v = raw }
        }
        return Result(status: v.status, signerEmail: v.email, signerName: v.name, inlineParts: content.inlineParts(),
                      htmlBody: content.firstHTML(), textBody: content.firstText())
    }

    private static func opaque(_ der: Data, from: String?, date: Date?, anchors: [SecCertificate]?, depth: Int) -> Result {
        switch cmsKind(der) {
        case .enveloped: return Result(status: .encrypted)
        case .other: return Result(status: .unreadable("Not an S/MIME signature"))
        case .signed: break
        }
        let v = verify(cms: der, detached: nil, from: from, date: date, anchors: anchors)
        guard let inner = v.content, !inner.isEmpty,
              let e = try? MIME.parse([UInt8](inner), fallbackType: nil, depth: depth) else {
            return Result(status: v.status, signerEmail: v.email, signerName: v.name)
        }
        return Result(status: v.status, signerEmail: v.email, signerName: v.name, inlineParts: e.inlineParts(), htmlBody: e.firstHTML(), textBody: e.firstText())
    }

    // MARK: CMS

    enum CMSKind { case signed, enveloped, other }

    /// ContentInfo's OID (1.2.840.113549.1.7.x): checked before CMSDecoder ever sees the bytes, so encrypted mail
    /// never reaches the keychain.
    static func cmsKind(_ der: Data) -> CMSKind {
        let b = [UInt8](der.prefix(24))
        let oid: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07]
        guard b.first == 0x30, b.count > oid.count else { return .other }
        for i in 1..<(b.count - oid.count) where Array(b[i..<(i + oid.count)]) == oid {
            switch b[i + oid.count] { case 0x02: return .signed; case 0x03: return .enveloped; default: return .other }
        }
        return .other
    }

    struct Verdict { var status: Status; var email: String?; var name: String?; var content: Data?; var signatureOK = false }

    static func verify(cms: Data, detached: Data?, from: String?, date: Date?, anchors: [SecCertificate]?) -> Verdict {
        guard cmsKind(cms) == .signed else { return Verdict(status: .unreadable("Not an S/MIME signature")) }
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let dec = decoder else { return Verdict(status: .unreadable("Couldn't read the signature")) }
        let up = cms.withUnsafeBytes { p in CMSDecoderUpdateMessage(dec, p.baseAddress!, p.count) }
        if let detached { CMSDecoderSetDetachedContent(dec, detached as CFData) }
        guard up == errSecSuccess, CMSDecoderFinalizeMessage(dec) == errSecSuccess else {
            return Verdict(status: .invalid("The signature couldn't be read"))
        }
        var content: CFData?
        if detached == nil { CMSDecoderCopyContent(dec, &content) }
        var n = 0
        CMSDecoderGetNumSigners(dec, &n)
        guard n > 0 else { return Verdict(status: .notSigned, content: content as Data?) }
        let sender = from?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let policy = SecPolicyCreateBasicX509()
        var outcome: Verdict?
        for i in 0..<min(n, 8) {
            var st = CMSSignerStatus.unsigned
            var trust: SecTrust?
            var code: OSStatus = 0
            // Signature only; trust is evaluated below, offline, at the receipt date.
            CMSDecoderCopySignerStatus(dec, i, policy, false, &st, &trust, &code)
            var cert: SecCertificate?
            CMSDecoderCopySignerCert(dec, i, &cert)
            var emails: [String] = []
            var e: CFString?
            if CMSDecoderCopySignerEmailAddress(dec, i, &e) == errSecSuccess, let e { emails.append(e as String) }
            var arr: CFArray?
            if let cert, SecCertificateCopyEmailAddresses(cert, &arr) == errSecSuccess, let a = arr as? [String] { emails += a }
            emails = emails.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            let name = cert.flatMap { SecCertificateCopySubjectSummary($0) as String? }
            let matched = !sender.isEmpty && emails.contains(sender)
            let email = matched ? sender : emails.first
            var v = Verdict(status: .invalid("The signature doesn't match the message"), email: email, name: name, content: content as Data?)
            if st == .valid {
                v.signatureOK = true
                let (trusted, why) = evaluate(trust, date: date, anchors: anchors)
                if !trusted {
                    v.status = .untrusted(why ?? "The signer's certificate isn't trusted on this Mac")
                } else if !matched {
                    v.status = .invalid("Signed by \(email ?? "an unknown address"), not by the sender")
                } else {
                    v.status = .verified
                    return v
                }
            }
            if outcome == nil || (v.signatureOK && outcome?.signatureOK != true) { outcome = v }
        }
        return outcome ?? Verdict(status: .notSigned)
    }

    /// Chain evaluation against the system roots, like Mail.app: missing intermediates may be fetched (AIA) and
    /// revocation is checked when reachable (soft-fail offline). Explicit `anchors` (tests) stay fully offline.
    /// Must run off the main thread (it can touch the network). `false` whenever it couldn't be evaluated.
    private static func evaluate(_ trust: SecTrust?, date: Date?, anchors: [SecCertificate]?) -> (Bool, String?) {
        guard let trust else { return (false, nil) }
        if let anchors {
            SecTrustSetNetworkFetchAllowed(trust, false)
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        } else {
            SecTrustSetNetworkFetchAllowed(trust, true)
            if let rev = SecPolicyCreateRevocation(kSecRevocationUseAnyAvailableMethod) {
                SecTrustSetPolicies(trust, [SecPolicyCreateBasicX509(), rev] as CFArray)
            }
        }
        if let date { SecTrustSetVerifyDate(trust, date as CFDate) }
        var err: CFError?
        if SecTrustEvaluateWithError(trust, &err) { return (true, nil) }
        let detail = err.map { CFErrorCopyDescription($0) as String }?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, detail.map { "The signer's certificate isn't trusted on this Mac: " + String($0.prefix(160)) })
    }
}

// MARK: - MIME

/// A small MIME parser for untrusted input: folded headers, nested multiparts, base64 / quoted-printable, caps on
/// size, part count and depth.
public enum MIME {
    public enum ParseError: Error, Equatable { case tooLarge, tooManyParts, tooDeep, malformed }

    public struct Entity: Sendable {
        /// Header names lower-cased, values unfolded.
        public var headers: [(name: String, value: String)]
        /// `type/subtype`, lower-cased.
        public var type: String
        public var params: [String: String]
        /// Decoded body (leaf parts).
        public var body: Data
        public var children: [Entity]
        /// multipart/signed: the first part exactly as it sits between the delimiters (what was signed).
        public var signedContent: Data?

        public func header(_ name: String) -> String? { headers.first { $0.name == name.lowercased() }?.value }
        public var contentId: String? { header("content-id").map(InlineImages.normalise).flatMap { $0.isEmpty ? nil : $0 } }
        public var filename: String? {
            let d = header("content-disposition").map { MIME.splitValue($0).params } ?? [:]
            return (d["filename"] ?? params["name"]).flatMap { $0.isEmpty ? nil : $0 }
        }
        var isSignedMultipart: Bool { type == "multipart/signed" && children.count >= 2 }
        var isPKCS7: Bool { type == "application/pkcs7-mime" || type == "application/x-pkcs7-mime" }

        func first(where f: (Entity) -> Bool) -> Entity? {
            if f(self) { return self }
            for c in children { if let e = c.first(where: f) { return e } }
            return nil
        }
        func leaves() -> [Entity] { children.isEmpty ? [self] : children.flatMap { $0.leaves() } }

        /// Images with a Content-ID (or a filename) through `InlineImages.parts`, so the usual caps apply.
        public func inlineParts() -> [String: InlineImages.Part] {
            let contents = leaves().filter { InlineImages.isImage($0.type) }.enumerated().map { i, e in
                AttachmentContent(id: "smime-\(i)", name: e.filename ?? "", contentType: e.type, contentId: e.contentId,
                                  isInline: true, data: e.body)
            }
            return InlineImages.parts(from: contents)
        }

        public func firstText() -> String? {
            guard let e = leaves().first(where: { $0.type == "text/plain" }) else { return nil }
            return MIME.text(e.body, charset: e.params["charset"])
        }

        public func firstHTML() -> String? {
            guard let e = leaves().first(where: { $0.type == "text/html" }) else { return nil }
            return MIME.text(e.body, charset: e.params["charset"])
        }
    }

    public static func parse(_ data: Data, fallbackType: String? = nil) throws -> Entity {
        try parse([UInt8](data), fallbackType: fallbackType)
    }

    static func parse(_ bytes: [UInt8], fallbackType: String?, depth: Int = 0) throws -> Entity {
        guard bytes.count <= SMIME.maxBytes else { throw ParseError.tooLarge }
        var count = 0
        return try entity(bytes[...], fallbackType: fallbackType, depth: depth, count: &count)
    }

    static func describe(_ e: Error) -> String {
        switch e as? ParseError {
        case .tooLarge: return "The signed message is too large to check"
        case .tooManyParts: return "The signed message has too many parts"
        case .tooDeep: return "The signed message is nested too deeply"
        default: return "The signed message couldn't be read"
        }
    }

    private static func entity(_ b: ArraySlice<UInt8>, fallbackType: String?, depth: Int, count: inout Int) throws -> Entity {
        guard depth <= SMIME.maxDepth else { throw ParseError.tooDeep }
        count += 1
        guard count <= SMIME.maxParts else { throw ParseError.tooManyParts }
        let (headers, bodyStart) = headerBlock(b)
        let body = b[bodyStart...]
        let ctHeader = headers.first { $0.name == "content-type" }?.value
        var (type, params) = splitValue(ctHeader ?? fallbackType ?? "text/plain")
        if type.isEmpty || !type.contains("/") { type = "text/plain" }
        var e = Entity(headers: headers, type: type, params: params, body: Data(), children: [], signedContent: nil)
        if type.hasPrefix("multipart/") {
            var boundary = params["boundary"] ?? ""
            if boundary.isEmpty, ctHeader == nil, let inferred = inferBoundary(body) { boundary = inferred; e.params["boundary"] = inferred }
            guard !boundary.isEmpty, boundary.utf8.count <= 200, let parts = split(body, boundary: boundary), !parts.isEmpty else {
                throw ParseError.malformed
            }
            let childType = type == "multipart/digest" ? "message/rfc822" : "text/plain"
            for p in parts { e.children.append(try entity(p, fallbackType: childType, depth: depth + 1, count: &count)) }
            if type == "multipart/signed" { e.signedContent = Data(parts[0]) }
        } else if type == "message/rfc822" {
            e.children = [try entity(decode(body, headers: headers)[...], fallbackType: nil, depth: depth + 1, count: &count)]
        } else {
            e.body = Data(decode(body, headers: headers))
        }
        return e
    }

    // MARK: headers

    /// Unfolded headers and where the body starts. No header block (first line isn't a header) → body is everything.
    static func headerBlock(_ b: ArraySlice<UInt8>) -> ([(name: String, value: String)], Int) {
        var out: [(name: String, value: String)] = []
        var i = b.startIndex
        while i < b.endIndex {
            let (end, next) = lineEnd(b, from: i)
            if end == i { return (out, next) }   // empty line: end of headers
            let line = String(decoding: b[i..<end], as: UTF8.self)
            if line.first == " " || line.first == "\t" {
                guard !out.isEmpty else { return ([], b.startIndex) }
                out[out.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let c = line.firstIndex(of: ":"), c != line.startIndex,
                      !line[..<c].contains(where: { $0 == " " || $0 == "\t" }) {
                out.append((line[..<c].lowercased(), line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)))
            } else {
                return out.isEmpty ? ([], b.startIndex) : (out, i)
            }
            i = next
        }
        return (out, b.endIndex)
    }

    /// `type/subtype; a=b; c="d;e"` → (lower-cased value, params with lower-cased names).
    public static func splitValue(_ s: String) -> (value: String, params: [String: String]) {
        var fields: [String] = []
        var cur = "", quoted = false, escaped = false
        for ch in s {
            if escaped { cur.append(ch); escaped = false; continue }
            if quoted && ch == "\\" { escaped = true; continue }
            if ch == "\"" { quoted.toggle(); continue }
            if ch == ";" && !quoted { fields.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        fields.append(cur)
        let value = fields[0].trimmingCharacters(in: .whitespaces).lowercased()
        var params: [String: String] = [:]
        for f in fields.dropFirst() {
            guard let eq = f.firstIndex(of: "=") else { continue }
            var k = f[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var v = f[f.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if k.hasSuffix("*") {   // RFC 2231 single-segment: charset'lang'value
                k.removeLast()
                if let q = v.lastIndex(of: "'") { v = String(v[v.index(after: q)...]).removingPercentEncoding ?? v }
            }
            if !k.isEmpty && params[k] == nil { params[k] = v }
        }
        return (value, params)
    }

    // MARK: bodies

    /// Parts between `--boundary` lines, each without the line break that belongs to the next delimiter. A missing
    /// close delimiter is tolerated.
    static func split(_ b: ArraySlice<UInt8>, boundary: String) -> [ArraySlice<UInt8>]? {
        let delim = Array(("--" + boundary).utf8)
        var parts: [ArraySlice<UInt8>] = []
        var start: Int?
        var i = b.startIndex
        while i < b.endIndex {
            let (end, next) = lineEnd(b, from: i)
            if end - i >= delim.count, b[i..<(i + delim.count)].elementsEqual(delim) {
                var rest = b[(i + delim.count)..<end]
                let close = rest.starts(with: [0x2D, 0x2D])
                if close { rest = rest.dropFirst(2) }
                if rest.allSatisfy(isSpace) {
                    if let s = start {
                        var e = i
                        if e > s, b[e - 1] == 0x0A { e -= 1; if e > s, b[e - 1] == 0x0D { e -= 1 } }
                        parts.append(b[s..<e])
                        guard parts.count <= SMIME.maxParts else { return nil }
                    }
                    if close { return parts }
                    start = next
                }
            }
            i = next
        }
        if let s = start, s < b.endIndex { parts.append(b[s..<b.endIndex]) }
        return parts
    }

    /// A headerless multipart: the first non-blank line `--x` names the boundary.
    private static func inferBoundary(_ b: ArraySlice<UInt8>) -> String? {
        var i = b.startIndex
        while i < b.endIndex {
            let (end, next) = lineEnd(b, from: i)
            if end > i {
                let line = String(decoding: b[i..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("--"), line.count > 2 else { return nil }
                return String(line.dropFirst(2))
            }
            i = next
        }
        return nil
    }

    static func decode(_ b: ArraySlice<UInt8>, headers: [(name: String, value: String)]) -> [UInt8] {
        let cte = headers.first { $0.name == "content-transfer-encoding" }?.value.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        switch cte {
        case "base64": return base64(b).map { [UInt8]($0) } ?? []
        case "quoted-printable": return quotedPrintable(b)
        default: return Array(b)
        }
    }

    static func base64(_ b: ArraySlice<UInt8>) -> Data? {
        var s = [UInt8]()
        s.reserveCapacity(b.count)
        for c in b where isBase64(c) && c != 0x3D { s.append(c) }
        while s.count % 4 != 0 { s.append(0x3D) }
        return Data(base64Encoded: Data(s))
    }

    public static func quotedPrintable(_ b: ArraySlice<UInt8>) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(b.count)
        var i = b.startIndex
        while i < b.endIndex {
            let c = b[i]
            guard c == 0x3D else { out.append(c); i += 1; continue }
            var j = i + 1
            while j < b.endIndex, b[j] == 0x20 || b[j] == 0x09 { j += 1 }
            if j < b.endIndex, b[j] == 0x0D || b[j] == 0x0A {   // soft line break
                if b[j] == 0x0D, j + 1 < b.endIndex, b[j + 1] == 0x0A { j += 1 }
                i = j + 1; continue
            }
            if j == b.endIndex { i = j; continue }
            if i + 2 < b.endIndex, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                out.append(h << 4 | l); i += 3
            } else { out.append(c); i += 1 }
        }
        return out
    }

    /// Bare LF → CRLF (the canonical form S/MIME signs).
    static func crlf(_ d: Data) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(d.count + d.count / 32)
        var prev: UInt8 = 0
        for c in d {
            if c == 0x0A && prev != 0x0D { out.append(0x0D) }
            out.append(c); prev = c
        }
        return Data(out)
    }

    static func text(_ d: Data, charset: String?) -> String {
        if let cs = charset?.trimmingCharacters(in: .whitespaces), !cs.isEmpty {
            let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
            if cf != kCFStringEncodingInvalidId,
               let s = String(data: d, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) { return s }
        }
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: bytes

    /// (end of line content without CR/LF, start of next line).
    static func lineEnd(_ b: ArraySlice<UInt8>, from i: Int) -> (Int, Int) {
        var j = i
        while j < b.endIndex, b[j] != 0x0A { j += 1 }
        let next = j < b.endIndex ? j + 1 : j
        var end = j
        if end > i, b[end - 1] == 0x0D { end -= 1 }
        return (end, next)
    }

    static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A }
    static func isBase64(_ c: UInt8) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2B || c == 0x2F || c == 0x3D
    }
    /// The first 512 bytes are base64 alphabet and whitespace only (a base64-wrapped DER blob, not MIME text).
    static func looksBase64(_ b: [UInt8]) -> Bool {
        let head = b.prefix(512)
        return !head.isEmpty && head.allSatisfy { isBase64($0) || isSpace($0) }
    }
    private static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x37
        case 0x61...0x66: return c - 0x57
        default: return nil
        }
    }
}

extension SMIME {
    /// The seal covers what the reader SHOWS, which is the server's copy of the body, not the p7m. A verified
    /// signature only counts when that displayed text is the signed content (an old signed mail attached as
    /// smime.p7m to a new unsigned mail must not earn the seal). Compares normalised word multisets (Dice ≥ 0.9),
    /// tolerant of the HTML rewriting Exchange does; no signed body to compare → false.
    public static func displayedMatchesSigned(_ displayed: String, displayedIsHTML: Bool, signed r: Result) -> Bool {
        let signedText: String
        if let h = r.htmlBody, !h.isEmpty { signedText = SearchText.indexableBody(h, isHTML: true, limit: 20_000) }
        else if let t = r.textBody, !t.isEmpty { signedText = SearchText.indexableBody(t, isHTML: false, limit: 20_000) }
        else { return false }
        func words(_ s: String) -> [String: Int] {
            var out: [String: Int] = [:]
            for w in s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) { out[String(w), default: 0] += 1 }
            return out
        }
        let a = words(SearchText.indexableBody(displayed, isHTML: displayedIsHTML, limit: 20_000)), b = words(signedText)
        let na = a.values.reduce(0, +), nb = b.values.reduce(0, +)
        guard na > 0, nb > 0 else { return na == nb }
        let common = a.reduce(0) { $0 + min($1.value, b[$1.key] ?? 0) }
        return Double(2 * common) / Double(na + nb) >= 0.9
    }

    /// The signed content carries a displayable body (the reader shows it instead of the server's copy).
    public static func hasSignedBody(_ r: Result) -> Bool { !(r.htmlBody ?? "").isEmpty || !(r.textBody ?? "").isEmpty }

    /// The body the reader shows for a sealed message: the signed content itself (HTML first), only when verified.
    /// nil otherwise (unverified, tampered, no signed body): the reader then shows the server's copy, unsealed.
    public static func signedBody(_ r: Result?) -> (text: String, isHTML: Bool)? {
        guard let r, r.isVerified else { return nil }
        if let h = r.htmlBody, !h.isEmpty { return (h, true) }
        if let t = r.textBody, !t.isEmpty { return (t, false) }
        return nil
    }

    private static let signatureTypes: Set<String> = ["application/pkcs7-signature", "application/x-pkcs7-signature"]

    /// FOLLOWUP-0.2: S/MIME plumbing the app handles itself (never a file for the user): a detached signature
    /// (smime.p7s / pkcs7-signature), a clear-signed wrapper (multipart/signed), or an opaque-signed p7m that says
    /// so (smime-type=signed-data). A bare pkcs7-mime / smime.p7m may be ENCRYPTED (the reader keeps that chip): no.
    public static func isSignaturePlumbing(_ a: AttachmentInfo) -> Bool {
        let name = a.name.trimmingCharacters(in: .whitespaces).lowercased()
        let (type, params) = MIME.splitValue(a.contentType)
        if name == "smime.p7s" || signatureTypes.contains(type) || type == "multipart/signed" { return true }
        if type == "application/pkcs7-mime" || type == "application/x-pkcs7-mime" {
            return (params["smime-type"] ?? "").lowercased() == "signed-data"
        }
        return false
    }

    /// Paperclip in the list / reader: `hasAttachments`, unless the attachment list is known and every file in it is
    /// S/MIME plumbing. Unknown list (never opened, not cached) → keep the paperclip.
    public static func showsPaperclip(_ m: MailMessage) -> Bool {
        guard m.hasAttachments else { return false }
        let files = m.attachments.filter { !$0.isInline }
        guard !files.isEmpty else { return true }
        return !files.allSatisfy(isSignaturePlumbing)
    }

    /// `r` downgraded when the displayed body isn't the signed content.
    public static func bound(_ r: Result, displayed: String, displayedIsHTML: Bool) -> Result {
        guard r.isVerified, !displayedMatchesSigned(displayed, displayedIsHTML: displayedIsHTML, signed: r) else { return r }
        var out = r
        out.status = .invalid("The text shown isn't the signed content")
        return out
    }
}
