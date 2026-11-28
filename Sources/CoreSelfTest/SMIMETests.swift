import Foundation
import Security
import MailCore

/// S/MIME: container detection, MIME parsing (multipart/signed → related, base64, quoted-printable), caps, and
/// CMSDecoder verification against synthetic fixtures (self-signed test cert, example.invalid; no private key here).
@MainActor
func runSMIMETests() {
    section("S/MIME signed mail: parsing, inline images, verification")
    func crlf(_ s: String) -> Data { Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8) }
    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    // Container detection + chip filter.
    let p7m = AttachmentInfo(id: "a1", name: "smime.p7m", contentType: "application/octet-stream", size: 76_000)
    let byType = AttachmentInfo(id: "a2", name: "x.bin", contentType: "multipart/signed; protocol=\"application/pkcs7-signature\"", size: 10)
    let pdf = AttachmentInfo(id: "a3", name: "Report.pdf", contentType: "application/pdf", size: 10)
    let logo = AttachmentInfo(id: "a4", name: "logo.png", contentType: "image/png", size: 10, isInline: true)
    check(SMIME.isContainer(p7m) && SMIME.isContainer(byType) && !SMIME.isContainer(pdf), "smime.p7m / multipart/signed detected, PDF not")
    check(SMIME.isContainer(AttachmentInfo(id: "x", name: "SMIME.P7M", contentType: "", size: 1)), "container name is case-insensitive")
    check(SMIME.files([p7m, pdf, logo]).map(\.id) == ["a3"], "chip list hides the container and inline parts")
    check(SMIME.files([p7m, pdf], keepContainers: true).map(\.id) == ["a1", "a3"], "container kept when it's the only way in")

    // Hand-built clear-signed mail: outer headers folded, related → html (QP) + png (base64, Content-ID).
    let msg = crlf("""
    From: a@example.invalid
    Content-Type: multipart/signed;
    \tprotocol="application/pkcs7-signature"; micalg=sha-256;
    \tboundary="outer"

    This is an S/MIME signed message
    --outer
    Content-Type: multipart/related; boundary=rel

    --rel
    Content-Type: text/html; charset="utf-8"
    Content-Transfer-Encoding: quoted-printable

    <p>Gr=C3=BC=C3=9Fe <img src=3D"cid:image001.png@01DB0000.ABCDEF00"></p>=
    <p>end</p>
    --rel
    Content-Type: image/png; name="image001.png"
    Content-ID: <image001.png@01DB0000.ABCDEF00>
    Content-Transfer-Encoding: base64

    \(png.prefix(40))
    \(png.dropFirst(40))
    --rel--
    --outer
    Content-Type: application/pkcs7-signature; name=smime.p7s
    Content-Transfer-Encoding: base64

    MIIBAAYJKoZIhvcNAQcCoIIB8TCCAe0=
    --outer--
    """)
    do {
        let root = try MIME.parse(msg)
        check(root.type == "multipart/signed" && root.params["boundary"] == "outer", "folded Content-Type unfolds, boundary read")
        check(root.children.count == 2 && root.children[0].type == "multipart/related", "signed → related + signature")
        let signed = String(decoding: root.signedContent ?? Data(), as: UTF8.self)
        check(signed.hasPrefix("Content-Type: multipart/related") && signed.hasSuffix("--rel--") && signed.contains("\r\n"),
              "signed part kept raw between the delimiters (CRLF, no delimiter line break)")
        let html = root.children[0].firstHTML() ?? ""
        check(html == "<p>Grüße <img src=\"cid:image001.png@01DB0000.ABCDEF00\"></p><p>end</p>", "quoted-printable + charset decode, soft break (\(html))")
        let parts = root.children[0].inlineParts()
        let key = InlineImages.normalise("cid:image001.png@01DB0000.ABCDEF00")
        check(parts[key]?.data == Data(base64Encoded: png) && parts[key]?.contentType == "image/png", "inline png under the normalised cid")
        let rewritten = InlineImages.rewrite(html, parts: parts)
        check(rewritten.resolved == 1 && rewritten.html.contains("data:image/png;base64,"), "existing rewrite resolves the cid")
    } catch { check(false, "hand-built multipart/signed parses (\(error))") }

    // Garbage / tampered signature never verifies; headerless, encrypted and bad input are handled.
    let garbage = SMIME.analyse(msg, from: "a@example.invalid")
    check(!garbage.isVerified, "garbage signature isn't verified (\(garbage.status))")
    check(garbage.inlineParts.count >= 1, "images still come out of a message whose signature fails")
    check(SMIME.analyse(Data("hello".utf8), from: nil).status == .notSigned, "plain text → not signed")
    check(SMIME.analyse(Data([0x30, 0x03, 0x02, 0x01, 0x00]), from: nil).status == .unreadable("Not an S/MIME signature"), "short DER → unreadable")
    let enveloped = Data([0x30, 0x80, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x03, 0xA0, 0x80, 0, 0, 0, 0])
    check(SMIME.analyse(enveloped, from: nil).status == .encrypted, "envelopedData → encrypted, never decoded")
    check(SMIME.analyse(crlf("Content-Type: application/pkcs7-mime; smime-type=enveloped-data; name=smime.p7m\n\nMIAG\n"), from: nil).status == .encrypted,
          "pkcs7-mime enveloped-data → encrypted")
    check(MIME.quotedPrintable(Array("a=3Db=\r\nc=ZZ=".utf8)[...]) == Array("a=bc=ZZ".utf8), "QP: hex, soft break, bad escapes kept")

    // Caps: size, part count, depth.
    let big = Data(count: SMIME.maxBytes + 1)
    check(SMIME.analyse(big, from: nil).status == .unreadable("The signed message is too large to check"), "> 25 MB rejected")
    var many = "Content-Type: multipart/mixed; boundary=b\n\n"
    for _ in 0..<(SMIME.maxParts + 5) { many += "--b\nContent-Type: text/plain\n\nx\n" }
    many += "--b--\n"
    check((try? MIME.parse(crlf(many))) == nil, "more than \(SMIME.maxParts) parts rejected")
    var deep = "x"
    for i in 0..<(SMIME.maxDepth + 2) { deep = "Content-Type: multipart/mixed; boundary=d\(i)\n\n--d\(i)\n\(deep)\n--d\(i)--" }
    check((try? MIME.parse(crlf(deep))) == nil, "nesting deeper than \(SMIME.maxDepth) rejected")
    var ok = "x"
    for i in 0..<3 { ok = "Content-Type: multipart/mixed; boundary=d\(i)\n\n--d\(i)\n\(ok)\n--d\(i)--" }
    check((try? MIME.parse(crlf(ok))) != nil, "shallow nesting parses")

    // Real CMS (synthetic self-signed signer). Detached (multipart/signed, mixed LF/CRLF as written) and opaque DER.
    guard let detached = Data(base64Encoded: smimeDetachedFixture), let opaque = Data(base64Encoded: smimeOpaqueFixture),
          let certDER = Data(base64Encoded: smimeCertFixture), let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
        check(false, "S/MIME fixtures decode"); return
    }
    let signer = "signer@example.invalid"
    for (name, data) in [("detached", detached), ("opaque", opaque), ("opaque base64", Data(opaque.base64EncodedString(options: .lineLength76Characters).utf8))] {
        let untrusted = SMIME.analyse(data, from: signer)
        var isUntrusted = false
        if case .untrusted(let why) = untrusted.status { isUntrusted = why.hasPrefix("The signer's certificate isn't trusted on this Mac") }
        check(isUntrusted, "\(name): valid signature, unknown cert → untrusted (\(untrusted.status))")
        let good = SMIME.analyse(data, from: "Signer@Example.INVALID", anchors: [cert])
        check(good.status == .verified && good.signerEmail == signer, "\(name): anchored cert + From match (any case) → verified (\(good.status))")
        check(good.signerName == "Test Signer", "\(name): signer name from the certificate (\(good.signerName ?? "nil"))")
        check(good.inlineParts[InlineImages.normalise("cid:logo@x")] != nil && (good.htmlBody ?? "").contains("logo"),
              "\(name): html + inline image from the signed content")
        let other = SMIME.analyse(data, from: "someone@example.invalid", anchors: [cert])
        check(!other.isVerified && other.status == .invalid("Signed by \(signer), not by the sender"), "\(name): From mismatch → not verified (\(other.status))")
        check(!SMIME.analyse(data, from: nil, anchors: [cert]).isVerified, "\(name): no From → not verified")
    }
    // Tamper: one byte of the signed html changes (detached), one byte of the encapsulated content (opaque).
    var t1 = [UInt8](detached)
    if let r = String(decoding: t1, as: UTF8.self).range(of: "logo <img") {
        let off = String(decoding: t1, as: UTF8.self).utf8.distance(from: String(decoding: t1, as: UTF8.self).utf8.startIndex, to: r.lowerBound)
        t1[off] ^= 0x01
    }
    let tampered = SMIME.analyse(Data(t1), from: signer, anchors: [cert])
    check(!tampered.isVerified, "detached: flipped byte in the signed part → not verified (\(tampered.status))")
    var t2 = [UInt8](opaque)
    if let i = (0..<(t2.count - 4)).first(where: { t2[$0] == 0x6C && t2[$0 + 1] == 0x6F && t2[$0 + 2] == 0x67 && t2[$0 + 3] == 0x6F }) { t2[i] ^= 0x01 }
    let tampered2 = SMIME.analyse(Data(t2), from: signer, anchors: [cert])
    check(!tampered2.isVerified, "opaque: flipped byte in the content → not verified (\(tampered2.status))")
    // A signed message only counts at the root: wrapped as message/rfc822, or under a one-part multipart/signed.
    let inner = String(decoding: detached, as: UTF8.self)
    let wrapped = Data("Content-Type: multipart/mixed; boundary=w\r\n\r\n--w\r\nContent-Type: message/rfc822\r\n\r\n\(inner)\r\n--w--\r\n".utf8)
    check(!SMIME.analyse(wrapped, from: signer, anchors: [cert]).isVerified, "signed mail nested in a forward → not verified")
    let onePart = Data("Content-Type: multipart/signed; protocol=\"application/pkcs7-signature\"; boundary=o\r\n\r\n--o\r\n\(inner)\r\n--o--\r\n".utf8)
    check(!SMIME.analyse(onePart, from: signer, anchors: [cert]).isVerified, "one-part multipart/signed wrapping a signed mail → not verified")
    // Trust is evaluated at the given date: before the cert was issued → not trusted.
    let past = SMIME.analyse(detached, from: signer, at: Date(timeIntervalSince1970: 0), anchors: [cert])
    check(!past.isVerified, "certificate checked at the receipt date (before it was issued → not verified)")
}

// openssl smime -sign (detached) of a multipart/related html + png, self-signed signer@example.invalid.
private let smimeDetachedFixture = "TUlNRS1WZXJzaW9uOiAxLjAKQ29udGVudC1UeXBlOiBtdWx0aXBhcnQvc2lnbmVkOyBwcm90b2NvbD0iYXBwbGljYXRpb24veC1wa2NzNy1zaWduYXR1cmUiOyBtaWNhbGc9InNoYS0yNTYiOyBib3VuZGFyeT0iLS0tLTQzQzA5RUQ2NDhDMDhFMDczMTgyMTVENTI1QzY3NUFEIgoKVGhpcyBpcyBhbiBTL01JTUUgc2lnbmVkIG1lc3NhZ2UKCi0tLS0tLTQzQzA5RUQ2NDhDMDhFMDczMTgyMTVENTI1QzY3NUFECkNvbnRlbnQtVHlwZTogbXVsdGlwYXJ0L3JlbGF0ZWQ7IGJvdW5kYXJ5PSJyZWwiDQoNCi0tcmVsDQpDb250ZW50LVR5cGU6IHRleHQvaHRtbDsgY2hhcnNldD11dGYtOA0KQ29udGVudC1UcmFuc2Zlci1FbmNvZGluZzogcXVvdGVkLXByaW50YWJsZQ0KDQo8cD5IaSA9RTI9ODA9OTQgbG9nbyA8aW1nIHNyYz0zRCJjaWQ6bG9nb0B4Ij48L3A+DQotLXJlbA0KQ29udGVudC1UeXBlOiBpbWFnZS9wbmcNCkNvbnRlbnQtSUQ6IDxsb2dvQHg+DQpDb250ZW50LVRyYW5zZmVyLUVuY29kaW5nOiBiYXNlNjQNCg0KaVZCT1J3MEtHZ29BQUFBTlNVaEVVZ0FBQUFFQUFBQUJDQVlBQUFBZkZjU0pBQUFBRFVsRVFWUjQybU5rK005UUR3QURoZ0dBV2pSOWF3QUFBQUJKUlU1RXJrSmdnZz09DQotLXJlbC0tDQoKLS0tLS0tNDNDMDlFRDY0OEMwOEUwNzMxODIxNUQ1MjVDNjc1QUQKQ29udGVudC1UeXBlOiBhcHBsaWNhdGlvbi94LXBrY3M3LXNpZ25hdHVyZTsgbmFtZT0ic21pbWUucDdzIgpDb250ZW50LVRyYW5zZmVyLUVuY29kaW5nOiBiYXNlNjQKQ29udGVudC1EaXNwb3NpdGlvbjogYXR0YWNobWVudDsgZmlsZW5hbWU9InNtaW1lLnA3cyIKCk1JSUQzd1lKS29aSWh2Y05BUWNDb0lJRDBEQ0NBOHdDQVFFeER6QU5CZ2xnaGtnQlpRTUVBZ0VGQURBTEJna3EKaGtpRzl3MEJCd0dnZ2dINk1JSUI5akNDQVp1Z0F3SUJBZ0lVRkMwZVVPNWpLT2kwZWhzMzR2b1dTbHo4TmhBdwpDZ1lJS29aSXpqMEVBd0l3UFRFVU1CSUdBMVVFQXd3TFZHVnpkQ0JUYVdkdVpYSXhKVEFqQmdrcWhraUc5dzBCCkNRRVdGbk5wWjI1bGNrQmxlR0Z0Y0d4bExtbHVkbUZzYVdRd0lCY05Nall4TVRJNE1EQTFPREUyV2hnUE1qRXkKTmpFeE1EUXdNRFU0TVRaYU1EMHhGREFTQmdOVkJBTU1DMVJsYzNRZ1UybG5ibVZ5TVNVd0l3WUpLb1pJaHZjTgpBUWtCRmhaemFXZHVaWEpBWlhoaGJYQnNaUzVwYm5aaGJHbGtNRmt3RXdZSEtvWkl6ajBDQVFZSUtvWkl6ajBECkFRY0RRZ0FFWmRQNjlYODdkUncyc0hOVlRZcTk2Qll3TXBCLzVramxGdHdNWSs0bW16WGhsUFJydFI4VEVqNlEKWlMxd3VLcnZXV2dsMlZKM0l1NjhmNWcrTHdORW1LTjNNSFV3SFFZRFZSME9CQllFRkxIK1NKSXpCaHArNzVyMApSUTR2Nkd3U3R2VVVNQThHQTFVZEV3RUIvd1FGTUFNQkFmOHdJUVlEVlIwUkJCb3dHSUVXYzJsbmJtVnlRR1Y0CllXMXdiR1V1YVc1MllXeHBaREFUQmdOVkhTVUVEREFLQmdnckJnRUZCUWNEQkRBTEJnTlZIUThFQkFNQ0I0QXcKQ2dZSUtvWkl6ajBFQXdJRFNRQXdSZ0loQUx3eGtwZzhpL2F6ZmdSZHkxUHozckl1RmFhdGdOSVdRbG9mYzF6ZwpwZ2dKQWlFQTZDRlpKWWJTYzZ0aVBNQlFad040bWZId2FOZmxNb280SVFDV29mbXF2RDh4Z2dHcE1JSUJwUUlCCkFUQlZNRDB4RkRBU0JnTlZCQU1NQzFSbGMzUWdVMmxuYm1WeU1TVXdJd1lKS29aSWh2Y05BUWtCRmhaemFXZHUKWlhKQVpYaGhiWEJzWlM1cGJuWmhiR2xrQWhRVUxSNVE3bU1vNkxSNkd6ZmkraFpLWFB3MkVEQU5CZ2xnaGtnQgpaUU1FQWdFRkFLQ0I1REFZQmdrcWhraUc5dzBCQ1FNeEN3WUpLb1pJaHZjTkFRY0JNQndHQ1NxR1NJYjNEUUVKCkJURVBGdzB5TmpFeE1qZ3dNRFU0TVRaYU1DOEdDU3FHU0liM0RRRUpCREVpQkNEeE1CcTBLb3o1NUJHcFpCdlIKdWZrUEpQa0RhN2hnUnlwRGRHajdHclorL2pCNUJna3Foa2lHOXcwQkNROHhiREJxTUFzR0NXQ0dTQUZsQXdRQgpLakFMQmdsZ2hrZ0JaUU1FQVJZd0N3WUpZSVpJQVdVREJBRUNNQW9HQ0NxR1NJYjNEUU1ITUE0R0NDcUdTSWIzCkRRTUNBZ0lBZ0RBTkJnZ3Foa2lHOXcwREFnSUJRREFIQmdVckRnTUNCekFOQmdncWhraUc5dzBEQWdJQktEQUsKQmdncWhrak9QUVFEQWdSSE1FVUNJRTFTNWJXajNtbGRnWXUxZklLa1ZxMmhUT3lCeXhxY0hBN0p0aUJtbW5SRwpBaUVBd00vM0FaVzFxeXExVTQ1QWJlUkV1SU1FVFdVaUVBYWp5THVwWnJsSnFXTT0KCi0tLS0tLTQzQzA5RUQ2NDhDMDhFMDczMTgyMTVENTI1QzY3NUFELS0KCg=="
// openssl smime -sign -nodetach -outform DER, same content and signer.
private let smimeOpaqueFixture = "MIIFcwYJKoZIhvcNAQcCoIIFZDCCBWACAQExDzANBglghkgBZQMEAgEFADCCAZ0GCSqGSIb3DQEHAaCCAY4EggGKQ29udGVudC1UeXBlOiBtdWx0aXBhcnQvcmVsYXRlZDsgYm91bmRhcnk9InJlbCINCg0KLS1yZWwNCkNvbnRlbnQtVHlwZTogdGV4dC9odG1sOyBjaGFyc2V0PXV0Zi04DQpDb250ZW50LVRyYW5zZmVyLUVuY29kaW5nOiBxdW90ZWQtcHJpbnRhYmxlDQoNCjxwPkhpID1FMj04MD05NCBsb2dvIDxpbWcgc3JjPTNEImNpZDpsb2dvQHgiPjwvcD4NCi0tcmVsDQpDb250ZW50LVR5cGU6IGltYWdlL3BuZw0KQ29udGVudC1JRDogPGxvZ29AeD4NCkNvbnRlbnQtVHJhbnNmZXItRW5jb2Rpbmc6IGJhc2U2NA0KDQppVkJPUncwS0dnb0FBQUFOU1VoRVVnQUFBQUVBQUFBQkNBWUFBQUFmRmNTSkFBQUFEVWxFUVZSNDJtTmsrTTlRRHdBRGhnR0FXalI5YXdBQUFBQkpSVTVFcmtKZ2dnPT0NCi0tcmVsLS0NCqCCAfowggH2MIIBm6ADAgECAhQULR5Q7mMo6LR6Gzfi+hZKXPw2EDAKBggqhkjOPQQDAjA9MRQwEgYDVQQDDAtUZXN0IFNpZ25lcjElMCMGCSqGSIb3DQEJARYWc2lnbmVyQGV4YW1wbGUuaW52YWxpZDAgFw0yNjExMjgwMDU4MTZaGA8yMTI2MTEwNDAwNTgxNlowPTEUMBIGA1UEAwwLVGVzdCBTaWduZXIxJTAjBgkqhkiG9w0BCQEWFnNpZ25lckBleGFtcGxlLmludmFsaWQwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAARl0/r1fzt1HDawc1VNir3oFjAykH/mSOUW3Axj7iabNeGU9Gu1HxMSPpBlLXC4qu9ZaCXZUnci7rx/mD4vA0SYo3cwdTAdBgNVHQ4EFgQUsf5IkjMGGn7vmvRFDi/obBK29RQwDwYDVR0TAQH/BAUwAwEB/zAhBgNVHREEGjAYgRZzaWduZXJAZXhhbXBsZS5pbnZhbGlkMBMGA1UdJQQMMAoGCCsGAQUFBwMEMAsGA1UdDwQEAwIHgDAKBggqhkjOPQQDAgNJADBGAiEAvDGSmDyL9rN+BF3LU/Pesi4Vpq2A0hZCWh9zXOCmCAkCIQDoIVklhtJzq2I8wFBnA3iZ8fBo1+UyijghAJah+aq8PzGCAakwggGlAgEBMFUwPTEUMBIGA1UEAwwLVGVzdCBTaWduZXIxJTAjBgkqhkiG9w0BCQEWFnNpZ25lckBleGFtcGxlLmludmFsaWQCFBQtHlDuYyjotHobN+L6Fkpc/DYQMA0GCWCGSAFlAwQCAQUAoIHkMBgGCSqGSIb3DQEJAzELBgkqhkiG9w0BBwEwHAYJKoZIhvcNAQkFMQ8XDTI2MTEyODAwNTgyM1owLwYJKoZIhvcNAQkEMSIEIPEwGrQqjPnkEalkG9G5+Q8k+QNruGBHKkN0aPsatn7+MHkGCSqGSIb3DQEJDzFsMGowCwYJYIZIAWUDBAEqMAsGCWCGSAFlAwQBFjALBglghkgBZQMEAQIwCgYIKoZIhvcNAwcwDgYIKoZIhvcNAwICAgCAMA0GCCqGSIb3DQMCAgFAMAcGBSsOAwIHMA0GCCqGSIb3DQMCAgEoMAoGCCqGSM49BAMCBEcwRQIhAJ1AyswhVPeVcTmyIPU8dCb8U6Skthct9SU2D0a3155RAiAckDIqhJLVzhg5qCvEx3PFl7Fo+WwQUur1zjHrNS+jEA=="
// The signer certificate (DER), used as the only trust anchor.
private let smimeCertFixture = "MIIB9jCCAZugAwIBAgIUFC0eUO5jKOi0ehs34voWSlz8NhAwCgYIKoZIzj0EAwIwPTEUMBIGA1UEAwwLVGVzdCBTaWduZXIxJTAjBgkqhkiG9w0BCQEWFnNpZ25lckBleGFtcGxlLmludmFsaWQwIBcNMjYxMTI4MDA1ODE2WhgPMjEyNjExMDQwMDU4MTZaMD0xFDASBgNVBAMMC1Rlc3QgU2lnbmVyMSUwIwYJKoZIhvcNAQkBFhZzaWduZXJAZXhhbXBsZS5pbnZhbGlkMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEZdP69X87dRw2sHNVTYq96BYwMpB/5kjlFtwMY+4mmzXhlPRrtR8TEj6QZS1wuKrvWWgl2VJ3Iu68f5g+LwNEmKN3MHUwHQYDVR0OBBYEFLH+SJIzBhp+75r0RQ4v6GwStvUUMA8GA1UdEwEB/wQFMAMBAf8wIQYDVR0RBBowGIEWc2lnbmVyQGV4YW1wbGUuaW52YWxpZDATBgNVHSUEDDAKBggrBgEFBQcDBDALBgNVHQ8EBAMCB4AwCgYIKoZIzj0EAwIDSQAwRgIhALwxkpg8i/azfgRdy1Pz3rIuFaatgNIWQlofc1zgpggJAiEA6CFZJYbSc6tiPMBQZwN4mfHwaNflMoo4IQCWofmqvD8="

/// The seal is bound to the DISPLAYED body: an old signed mail attached to a new unsigned one doesn't verify.
@MainActor func runSMIMEBindingTests() {
    section("S/MIME: seal bound to the displayed body")
    let signedHTML = "<p>Hallo Ryan,</p><p>anbei die Offerte für das Projekt. Beste Grüsse</p>"
    let ok = SMIME.Result(status: .verified, signerEmail: "a@example.invalid", htmlBody: signedHTML)
    check(SMIME.bound(ok, displayed: "<div style=\"x\"><p>Hallo Ryan,</p><p>anbei die Offerte für das Projekt.</p><p>Beste Grüsse</p></div>",
                      displayedIsHTML: true).isVerified, "smime binding: same text, rewritten HTML → stays verified")
    check(!SMIME.bound(ok, displayed: "<p>Bitte überweisen Sie CHF 48'000 auf das neue Konto.</p>", displayedIsHTML: true).isVerified,
          "smime binding: different displayed text → not verified (replayed p7m)")
    check(!SMIME.bound(SMIME.Result(status: .verified), displayed: "<p>x</p>", displayedIsHTML: true).isVerified,
          "smime binding: no signed body to compare → not verified")
    check(SMIME.bound(SMIME.Result(status: .verified, textBody: "Hello,\r\nsee you Monday.\r\nJo"), displayed: "Hello,\nsee you Monday.\nJo",
                      displayedIsHTML: false).isVerified, "smime binding: text/plain signed body compared")
}
