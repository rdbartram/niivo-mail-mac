import Foundation

// COMPOSE02: export / import of signatures and templates as one JSON file (Mail Settings → Identities).
// Only the signatures and templates travel: no identity defaults (keyed by this tenant's addresses), no rules.
// Import never trusts the file: unknown format or a newer version is refused as a whole, everything is validated
// before anything is saved, HTML is re-parsed by the composer's allow-list parser and re-serialised (the same path a
// saved signature takes: RichHTML.parse → RichDoc → RichHTML.html), so scripts, event handlers, `javascript:` links,
// remote and `data:` images never survive. Images are checked by their magic bytes, not the declared type, and get
// fresh content ids. Every imported item gets a fresh id.

public struct ComposerLibraryFile: Codable, Sendable, Hashable {
    public static let format = "niivo.composer-library"
    public static let version = 1

    public struct Image: Codable, Sendable, Hashable {
        public var cid: String
        public var name: String
        public var contentType: String
        public var data: Data
        public init(cid: String, name: String, contentType: String, data: Data) {
            self.cid = cid; self.name = name; self.contentType = contentType; self.data = data
        }
    }
    public struct Signature: Codable, Sendable, Hashable {
        public var name: String
        public var html: String
        public var images: [Image]
        public init(name: String, html: String, images: [Image] = []) { self.name = name; self.html = html; self.images = images }
    }
    public struct Template: Codable, Sendable, Hashable {
        public var name: String
        public var shortcut: String
        public var html: String
        public init(name: String, shortcut: String, html: String) { self.name = name; self.shortcut = shortcut; self.html = html }
    }

    public var format: String
    public var version: Int
    public var signatures: [Signature]
    public var templates: [Template]
    public init(signatures: [Signature] = [], templates: [Template] = []) {
        format = Self.format; version = Self.version; self.signatures = signatures; self.templates = templates
    }
}

public enum ComposerLibraryImportError: Error, Sendable, Equatable {
    case tooLarge
    case notJSON
    case wrongFormat
    case unsupportedVersion(Int)
    case invalid(String)

    public var message: String {
        switch self {
        case .tooLarge: "The file is too large to be a signature and template export."
        case .notJSON: "The file isn't a valid export (not readable JSON)."
        case .wrongFormat: "The file isn't a niivo signature and template export."
        case .unsupportedVersion(let v): "The export was made by a newer version of niivo (format \(v)). Update niivo and try again."
        case .invalid(let why): "The export can't be imported: \(why)"
        }
    }
}

public struct ComposerLibraryImportResult: Sendable, Hashable {
    public var preferences: ComposerPreferences
    public var library: TemplateLibrary
    public var addedSignatures = 0
    public var addedTemplates = 0
    /// Identical items already present (re-importing the same file adds nothing).
    public var skippedDuplicates = 0
    /// Templates whose shortcut is already used here: imported without a shortcut.
    public var clearedShortcuts: [String] = []
    /// Images dropped (unknown type, too large, not referenced).
    public var droppedImages = 0

    public var summary: String {
        var parts = ["\(addedSignatures) signature\(addedSignatures == 1 ? "" : "s")", "\(addedTemplates) template\(addedTemplates == 1 ? "" : "s") imported"]
        if skippedDuplicates > 0 { parts.append("\(skippedDuplicates) already here") }
        if !clearedShortcuts.isEmpty { parts.append("shortcut already in use, left empty: " + clearedShortcuts.map { ";" + $0 }.joined(separator: ", ")) }
        if droppedImages > 0 { parts.append("\(droppedImages) image\(droppedImages == 1 ? "" : "s") left out") }
        return parts.joined(separator: " · ")
    }
}

public enum ComposerLibraryTransfer {
    public static let maxFileBytes = 25 * 1024 * 1024
    public static let maxItems = 200
    public static let maxHTMLBytes = 256 * 1024
    public static let maxNameLength = 120
    public static let maxImagesPerSignature = 10
    public static let maxImageBytes = 1024 * 1024

    // MARK: Export

    public static func export(_ prefs: ComposerPreferences, _ library: TemplateLibrary) -> ComposerLibraryFile {
        ComposerLibraryFile(
            signatures: prefs.signatures.map { s in
                .init(name: s.name, html: s.html, images: s.images.map { .init(cid: $0.cid, name: $0.name, contentType: $0.contentType, data: $0.data) })
            },
            templates: library.templates.map { .init(name: $0.name, shortcut: $0.shortcut, html: $0.html) })
    }

    public static func encode(_ file: ComposerLibraryFile) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(file)
    }

    // MARK: Import

    /// Strict decode: refuses anything that isn't our format at a version we understand.
    public static func decode(_ data: Data) throws(ComposerLibraryImportError) -> ComposerLibraryFile {
        guard data.count <= maxFileBytes else { throw .tooLarge }
        struct Header: Decodable { var format: String?; var version: Int? }
        guard let h = try? JSONDecoder().decode(Header.self, from: data) else { throw .notJSON }
        guard h.format == ComposerLibraryFile.format else { throw .wrongFormat }
        guard let v = h.version else { throw .wrongFormat }
        guard v == ComposerLibraryFile.version else { throw .unsupportedVersion(v) }
        guard let f = try? JSONDecoder().decode(ComposerLibraryFile.self, from: data) else { throw .invalid("an item is missing a field or has the wrong type.") }
        guard f.signatures.count <= maxItems, f.templates.count <= maxItems else { throw .invalid("more than \(maxItems) items.") }
        for (i, s) in f.signatures.enumerated() {
            guard s.html.utf8.count <= maxHTMLBytes else { throw .invalid("signature \(i + 1) is too long.") }
            guard s.images.count <= maxImagesPerSignature else { throw .invalid("signature \(i + 1) has too many images.") }
        }
        for (i, t) in f.templates.enumerated() where t.html.utf8.count > maxHTMLBytes { throw .invalid("template \(i + 1) is too long.") }
        return f
    }

    /// Image type from the bytes (PNG, JPEG, GIF only); nil = refused.
    public static func sniffImageType(_ d: Data) -> String? {
        let b = [UInt8](d.prefix(8))
        if b.count >= 8, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "image/png" }
        if b.count >= 3, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "image/jpeg" }
        if b.count >= 6, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 { return "image/gif" }
        return nil
    }

    static func cleanName(_ s: String, fallback: String) -> String {
        let t = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? fallback : String(t.prefix(maxNameLength))
    }

    /// The composer's own sanitising round trip. `images` maps file cids to fresh ones; image runs whose cid isn't in
    /// the map are removed (templates pass an empty map: no images in templates).
    static func sanitise(_ html: String, images: [String: String]) -> (doc: RichDoc, usedCids: Set<String>) {
        var doc = RichHTML.parse(RichHTML.split(html).editable, makeCID: { "dropped-" + UUID().uuidString }).doc
        var used = Set<String>()
        doc.blocks = doc.blocks.map { b in
            var nb = b
            nb.signature = false
            nb.runs = b.runs.compactMap { r in
                guard let img = r.image else { return r }
                guard let fresh = images[img.cid] else { return nil }
                used.insert(fresh)
                var nr = r; nr.image = RichImage(cid: fresh, alt: img.alt, width: img.width)
                return nr
            }
            return nb
        }
        return (doc.normalised(), used)
    }

    /// The document with image cids blanked: an export re-imported gets fresh cids but is the same signature.
    static func shape(_ d: RichDoc) -> RichDoc {
        RichDoc(d.blocks.map { b in
            var nb = b
            nb.runs = b.runs.map { r in var nr = r; if let i = r.image { nr.image = RichImage(cid: "", alt: i.alt, width: i.width) }; return nr }
            return nb
        })
    }

    /// Validates and merges `file` into the current signatures / templates. Nothing is written here; the caller
    /// saves the result. Existing items are never changed.
    public static func merge(_ file: ComposerLibraryFile, into prefs: ComposerPreferences, library: TemplateLibrary,
                             makeCID: () -> String = { UUID().uuidString.lowercased() + "@niivo" }) -> ComposerLibraryImportResult {
        var r = ComposerLibraryImportResult(preferences: prefs, library: library)
        for s in file.signatures {
            var map: [String: String] = [:], imgs: [SignatureImage] = [], fresh: [String: SignatureImage] = [:]
            for i in s.images {
                guard i.data.count <= maxImageBytes, let type = sniffImageType(i.data), map[i.cid] == nil else { r.droppedImages += 1; continue }
                let c = makeCID()
                map[i.cid] = c
                fresh[c] = SignatureImage(cid: c, name: cleanName(i.name, fallback: "image"), contentType: type, data: i.data)
            }
            let (doc, used) = sanitise(s.html, images: map)
            r.droppedImages += fresh.count - used.count
            imgs = used.sorted().compactMap { fresh[$0] }
            let name = cleanName(s.name, fallback: "Signature")
            let html = RichHTML.html(doc)
            if r.preferences.signatures.contains(where: { $0.name == name && shape($0.doc) == shape(doc) && Set($0.images.map(\.data)) == Set(imgs.map(\.data)) }) {
                r.skippedDuplicates += 1; continue
            }
            r.preferences.signatures.append(MailSignature(name: name, html: html, images: imgs))
            r.addedSignatures += 1
        }
        for t in file.templates {
            let doc = sanitise(t.html, images: [:]).doc
            let name = cleanName(t.name, fallback: "Template")
            var shortcut = TemplateShortcut.normalise(t.shortcut) ?? ""
            if r.library.templates.contains(where: { $0.name == name && $0.doc == doc && $0.shortcut == shortcut }) {
                r.skippedDuplicates += 1; continue
            }
            if !shortcut.isEmpty, r.library.template(shortcut: shortcut) != nil { r.clearedShortcuts.append(shortcut); shortcut = "" }
            r.library.templates.append(MailTemplate(name: name, shortcut: shortcut, html: RichHTML.html(doc)))
            r.addedTemplates += 1
        }
        return r
    }

    /// Default file name for the save panel.
    public static func suggestedFileName(now: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return "niivo-signatures-templates-\(f.string(from: now)).json"
    }
}
