import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MailCore

// COMPOSE02: @mentions, expand a group token, image size on send, writing direction, Emoji & Symbols, export /
// import of signatures and templates. Pure rules: MailCore/ComposerMentions.swift, ComposerGroupExpand.swift,
// ComposerImageResize.swift, ComposeDirection.swift, ComposerLibraryTransfer.swift (CoreSelfTest Composer02Tests).
// Views here are built and stub-tested through MailCore only: not clicked through in the app.

// MARK: - @mentions

@MainActor @Observable
final class MentionAutocomplete {
    var items: [RecipientSuggestion] = []
    var highlighted = 0
    /// Top-left of the "@" in the editor's visible area (SwiftUI coordinates of the editor frame).
    var anchor: CGPoint = .zero
    @ObservationIgnored var range: NSRange?
    @ObservationIgnored var query: String?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored weak var composer: ComposerState?
    var isOpen: Bool { !items.isEmpty }

    func close() { task?.cancel(); task = nil; items = []; highlighted = 0; range = nil; query = nil }
    func move(_ d: Int) { guard !items.isEmpty else { return }; highlighted = (highlighted + d + items.count) % items.count }
}

/// Mention popups per composer editor. Only editors with a mounted `MentionPopup` (real composers, not the
/// signature / template editors in Settings) take part.
@MainActor
final class MentionHub {
    static let shared = MentionHub()
    weak var mail: MailModel?
    private let boxes = NSMapTable<ComposerEditorState, MentionAutocomplete>.weakToStrongObjects()

    func box(for c: ComposerState) -> MentionAutocomplete {
        if let b = boxes.object(forKey: c.editor) { return b }
        let b = MentionAutocomplete()
        b.composer = c
        boxes.setObject(b, forKey: c.editor)
        return b
    }

    func dismissIfOpen(_ e: ComposerEditorState) -> Bool {
        guard let b = boxes.object(forKey: e), b.isOpen else { return false }
        b.close()
        return true
    }

    /// After an edit or a caret move: open, refine or close the popup from the text before the cursor.
    func textChanged(_ tv: ComposerTextView) {
        guard let e = tv.editorState, let b = boxes.object(forKey: e) else { return }
        guard tv.window?.firstResponder === tv, !tv.hasMarkedText(), tv.selectedRange().length == 0 else { b.close(); return }
        let ns = tv.string as NSString
        let cursor = tv.selectedRange().location
        guard cursor > 0, cursor <= ns.length else { b.close(); return }
        let pr = ns.paragraphRange(for: NSRange(location: cursor - 1, length: 0))
        let before = ns.substring(with: NSRange(location: pr.location, length: cursor - pr.location))
        guard let t = MentionTrigger.query(before) else { b.close(); return }
        let r = NSRange(location: cursor - t.utf16Length, length: t.utf16Length)
        // An "@" that is already part of a link (a finished mention, an address) doesn't reopen the popup.
        if e.storage.length > r.location, e.storage.attribute(.nvLink, at: r.location, effectiveRange: nil) != nil { b.close(); return }
        b.range = r
        b.anchor = anchor(tv, at: r.location)
        guard t.query != b.query else { return }
        b.query = t.query
        b.task?.cancel()
        guard !t.query.isEmpty, let mail else { b.items = []; return }
        let q = t.query
        let store = mail.store
        let seen = mail.recentAddresses.values.filter { RecipientRanker.match(q, name: $0.name, address: $0.address) > 0 }.prefix(40)
            .map { RecipientSuggestion(address: $0.address, name: $0.name, source: .recent, relevance: 0.1) }
        b.task = Task { @MainActor [weak b] in
            // CommGraph people come from the store: read off the main thread.
            let graph = await Task.detached(priority: .userInitiated) { RecipientRanker.recent(from: store?.graph?.people() ?? [], query: q) }.value
            guard let b, !Task.isCancelled else { return }
            let local = graph + Array(seen)
            b.items = MentionTrigger.suggestions(q, candidates: local)
            b.highlighted = 0
            guard q.count >= 2, let svc = ComposeHub.shared.service else { return }
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            let remote = await svc.recipients(q)
            guard !Task.isCancelled else { return }
            let prev = b.items.indices.contains(b.highlighted) ? b.items[b.highlighted].id : nil
            b.items = MentionTrigger.suggestions(q, candidates: local + remote)
            b.highlighted = prev.flatMap { p in b.items.firstIndex { $0.id == p } } ?? 0
        }
    }

    /// Keys while the popup is open (true = consumed).
    func handle(_ s: Selector, in tv: ComposerTextView) -> Bool {
        guard let e = tv.editorState, let b = boxes.object(forKey: e), b.range != nil else { return false }
        switch s {
        case #selector(NSResponder.cancelOperation(_:)) where b.isOpen: b.close(); return true
        case #selector(NSResponder.moveDown(_:)) where b.isOpen: b.move(1); return true
        case #selector(NSResponder.moveUp(_:)) where b.isOpen: b.move(-1); return true
        case #selector(NSResponder.insertNewline(_:)) where b.isOpen, #selector(NSResponder.insertTab(_:)) where b.isOpen:
            pick(b.items[b.highlighted], in: e); return true
        default: return false
        }
    }

    func pick(_ s: RecipientSuggestion, in e: ComposerEditorState) {
        guard let b = boxes.object(forKey: e), let r = b.range, NSMaxRange(r) <= e.storage.length,
              (e.storage.string as NSString).substring(with: NSRange(location: r.location, length: 1)) == "@" else { boxes.object(forKey: e)?.close(); return }
        let who = s.emailAddress
        b.close()
        e.insert(MentionInsert.doc(who), at: r)
        if let tv = e.textView {   // keep typing unlinked after the mention
            var t = tv.typingAttributes
            for k in [NSAttributedString.Key.nvLink, .link, .underlineStyle] { t.removeValue(forKey: k) }
            t.merge(RichTextBridge.display(t)) { $1 }
            t.removeValue(forKey: .link); t.removeValue(forKey: .underlineStyle)
            tv.typingAttributes = t
        }
        if let c = b.composer { c.to = MentionInsert.to(adding: who, to: c.to, cc: c.cc, bcc: c.bcc) }
    }

    private func anchor(_ tv: NSTextView, at loc: Int) -> CGPoint {
        guard let lm = tv.layoutManager, let tc = tv.textContainer, let clip = tv.enclosingScrollView?.contentView else { return .zero }
        let gr = lm.glyphRange(forCharacterRange: NSRange(location: loc, length: 1), actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: gr, in: tc)
        rect.origin.x += tv.textContainerOrigin.x; rect.origin.y += tv.textContainerOrigin.y
        let inClip = tv.convert(rect, to: clip)
        return CGPoint(x: max(0, inClip.minX - clip.bounds.minX), y: max(0, inClip.maxY - clip.bounds.minY))
    }
}

/// Overlay on the composer editor: the people list under the "@".
struct MentionPopup: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var composer: ComposerState

    var body: some View {
        let box = MentionHub.shared.box(for: composer)
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if box.isOpen {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(box.items.enumerated()), id: \.element.id) { i, s in
                        Button { MentionHub.shared.pick(s, in: composer.editor) } label: {
                            HStack(spacing: 6) {
                                NSymbol("at").font(.caption).foregroundStyle(.secondary).frame(width: 14)
                                Text(s.name.isEmpty ? s.address : s.name).lineLimit(1)
                                if !s.name.isEmpty { Text(s.address).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            .padding(.vertical, 3).padding(.horizontal, 8)
                            .frame(maxWidth: 360, alignment: .leading)
                            .background(i == box.highlighted ? Color.accentColor.opacity(0.18) : .clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.callout)
                .fixedSize()
                .background(skin.brand ? AnyShapeStyle(skin.card) : AnyShapeStyle(.regularMaterial), in: skin.rounded)
                .overlay { skin.rounded.stroke(Color.secondary.opacity(0.25)) }
                .offset(x: box.anchor.x, y: box.anchor.y + 2)
                .help(L("↑ ↓ to choose, ↩ or Tab to mention (adds them to To), Esc to close"))
                .accessibilityLabel(L("Mention someone"))
            }
        }
        .onAppear { MentionHub.shared.mail = app.mail }
    }
}

// MARK: - Expand a group / distribution list token

@MainActor
enum GroupTokenExpander {
    static func canOffer(_ a: EmailAddress, composer c: ComposerState, knownGroup: Bool) -> Bool {
        knownGroup || (ComposeHub.shared.tips[c.id] ?? []).contains { $0.address.lowercased() == a.address.lowercased() && ($0.totalMemberCount ?? 0) > 1 }
    }

    static func expand(_ a: EmailAddress, field: RecipientFieldKind, in c: ComposerState, mail: MailModel) {
        let name = a.name.isEmpty ? a.address : a.name
        guard let svc = mail.groups.searchService as? GroupExpansionService else {
            c.error = L("Groups can't be expanded: niivo has no permission to read group members."); return
        }
        Task { @MainActor in
            do {
                guard let id = try await svc.groupId(forMail: a.address) else { c.error = "\(name) isn't a group niivo can expand."; return }
                let page = try await svc.expandMembers(groupId: id, limit: GroupExpansion.hardCap)
                var outcome = GroupExpansion.plan(group: a, page: page, existing: c.allRecipients)
                if case .confirm(let n, _) = outcome {
                    let alert = NSAlert()
                    alert.messageText = "Expand \(name) into \(n) recipients?"
                    alert.informativeText = "Everyone will see the full list of recipients in To or Cc. Use Bcc to keep it private."
                    alert.addButton(withTitle: "Expand")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    outcome = GroupExpansion.plan(group: a, page: page, existing: c.allRecipients, confirmed: true)
                }
                switch outcome {
                case .replace(let members):
                    c[keyPath: field.tokens] = GroupExpansion.replacing(a, with: members.map(\.address), in: c[keyPath: field.tokens])
                    for m in members where m.isGroup { ComposeHub.shared.groupAddresses.insert(m.address.address.lowercased()) }
                    c.error = nil
                case .keep(let why): c.error = why
                case .confirm: break
                }
            } catch {
                c.error = "Couldn't expand \(name): the group's members couldn't be read."
            }
        }
    }
}

/// Context menu of a recipient token.
struct RecipientTokenMenu: View {
    @Environment(AppModel.self) private var app
    var composer: ComposerState
    var field: RecipientFieldKind
    var address: EmailAddress
    var knownGroup: Bool
    var body: some View {
        if GroupTokenExpander.canOffer(address, composer: composer, knownGroup: knownGroup) {
            Button(L("Expand Group")) { GroupTokenExpander.expand(address, field: field, in: composer, mail: app.mail) }
        }
        Button(L("Copy Address")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(address.address, forType: .string) }
    }
}

// MARK: - Image size on send

/// Per composer: the chosen size and, for every image the composer changed, its original (switching size re-derives
/// from the original; Actual Size puts it back, minus GPS).
@MainActor @Observable
final class ImageSizeHub {
    static let shared = ImageSizeHub()
    var choice: [UUID: ImageSendSize] = [:]
    /// Bumped from the editor's `didChangeText` when its inline image set changes (inlineImages isn't observed).
    var inlineRevision: [ObjectIdentifier: Int] = [:]

    /// Per editor, released with it: originals of changed images (by current id) and the size each id was made for.
    final class Book { var originals: [UUID: OutgoingAttachment] = [:]; var applied: [UUID: ImageSendSize] = [:]; var inlineKey = "" }
    @ObservationIgnored private let books = NSMapTable<ComposerEditorState, Book>.weakToStrongObjects()
    private func book(_ e: ComposerEditorState) -> Book {
        if let b = books.object(forKey: e) { return b }
        let b = Book(); books.setObject(b, forKey: e); return b
    }

    static func inlineKey(_ e: ComposerEditorState) -> String { e.inlineImages.map { "\($0.key)=\($0.value.id)" }.sorted().joined(separator: ",") }

    func noteEdit(_ e: ComposerEditorState) {
        let k = Self.inlineKey(e), b = book(e)
        guard k != b.inlineKey else { return }
        b.inlineKey = k
        inlineRevision[ObjectIdentifier(e), default: 0] += 1
    }

    func size(_ c: ComposerState) -> ImageSendSize { choice[c.id] ?? .actual }

    /// Queued on the editor's save chain: an autosave or send waits for it (MailModel.send awaits `waitForSave`), so
    /// the original bytes never overtake the resized ones. ImageIO work runs detached.
    func process(_ c: ComposerState) async {
        let size = size(c), e = c.editor
        _ = await e.serialSave { [weak self] in
            await self?.run(size, e)
            return true
        }
    }

    private func convert(_ a: OutgoingAttachment, _ size: ImageSendSize, _ b: Book) async -> OutgoingAttachment? {
        let orig = b.originals[a.id] ?? a
        let out = await Task.detached(priority: .userInitiated) { ComposerImageResize.apply(size, to: orig) }.value
        let next = out ?? orig
        b.originals.removeValue(forKey: a.id); b.applied.removeValue(forKey: a.id)
        if next.id != orig.id { b.originals[next.id] = orig }   // only changed images keep their original
        b.applied[next.id] = size
        return next.id == a.id ? nil : next
    }

    private func run(_ size: ImageSendSize, _ e: ComposerEditorState) async {
        var changed = false
        let b = book(e)
        // A OneDrive file attached as a copy keeps its bytes and name (its label warning is keyed by name).
        for a in e.attachments where ComposerImageResize.handles(a) && b.applied[a.id] != size && e.cloudCopyLabels[a.name] == nil {
            guard let next = await convert(a, size, b), let i = e.attachments.firstIndex(where: { $0.id == a.id }) else { continue }
            e.attachments[i] = next
            AttachmentProgress.shared.stop(a.id)
            let id = next.id
            AttachmentProgress.shared.observe(id) { [weak e] s, t in Task { @MainActor in e?.progress[id] = t > 0 ? Double(s) / Double(t) : 1 } }
            changed = true
        }
        for (cid, a) in e.inlineImages where ComposerImageResize.handles(a) && b.applied[a.id] != size {
            guard let next = await convert(a, size, b), e.inlineImages[cid]?.id == a.id else { continue }
            e.inlineImages[cid] = next
            changed = true
        }
        let live = Set(e.attachments.map(\.id) + e.inlineImages.values.map(\.id))
        b.originals = b.originals.filter { live.contains($0.key) }; b.applied = b.applied.filter { live.contains($0.key) }
        b.inlineKey = Self.inlineKey(e)
        if changed { e.onFormat?() }
    }
}

/// Invisible: re-runs the size pass when images are added or the size changes.
struct ComposerImageSizeWatcher: View {
    var composer: ComposerState
    var body: some View {
        let hub = ImageSizeHub.shared
        let e = composer.editor
        let key = "\(hub.size(composer).rawValue)|\(e.attachments.map(\.id))|\(hub.inlineRevision[ObjectIdentifier(e)] ?? 0)|\(ImageSizeHub.inlineKey(e))"
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            .task(id: key) { await hub.process(composer) }
    }
}

// MARK: - Writing direction

extension ComposerEditorState {
    /// Automatic = per paragraph from the text in the editor (NSWritingDirection.natural), and the first strong
    /// character for the sent message. Forced = every paragraph and the sent wrapper (`dir`).
    func setDirection(_ d: ComposeDirection, restyle: Bool = true) {
        direction = d
        switch d {
        case .auto: RichTextBridge.forcedDirection.removeObject(forKey: storage)
        case .leftToRight: RichTextBridge.forcedDirection.setObject(NSNumber(value: NSWritingDirection.leftToRight.rawValue), forKey: storage)
        case .rightToLeft: RichTextBridge.forcedDirection.setObject(NSNumber(value: NSWritingDirection.rightToLeft.rawValue), forKey: storage)
        }
        guard restyle else { return }
        // restyle rebuilds every paragraph style from the block attributes, with the override (or without it: natural).
        if storage.length > 0 { RichTextBridge.restyle(storage, NSRange(location: 0, length: storage.length)) }
        if let tv = textView, let p = (tv.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
            p.baseWritingDirection = d == .rightToLeft ? .rightToLeft : d == .leftToRight ? .leftToRight : .natural
            tv.typingAttributes[.paragraphStyle] = p
        }
        onFormat?()
    }
}

// MARK: - Emoji & Symbols

@MainActor
enum ComposerEmoji {
    /// Focuses the editor (the palette inserts into the first responder), then opens the system palette.
    static func open(_ e: ComposerEditorState?) {
        if let tv = e?.textView { tv.window?.makeFirstResponder(tv) }
        NSApp.orderFrontCharacterPalette(nil)
    }

    /// The composer editor that has focus in the key window, if any.
    static var focused: ComposerTextView? { NSApp.keyWindow?.firstResponder as? ComposerTextView }
}

struct ComposerEmojiButton: View {
    var editor: ComposerEditorState
    var body: some View {
        Button { ComposerEmoji.open(editor) } label: { NSymbol("face.smiling", size: 14) }
            .buttonStyle(.borderless)
            .help(L("Emoji & Symbols (⌃⌘Space)"))
            .accessibilityLabel(L("Emoji & Symbols"))
    }
}

/// ⋯ menu additions: text direction, image size, emoji.
struct ComposerMoreMenu02: View {
    var composer: ComposerState
    var body: some View {
        let e = composer.editor
        let hub = ImageSizeHub.shared
        Menu(L("Text Direction")) {
            ForEach(ComposeDirection.allCases) { d in
                Toggle(L(d.title), isOn: Binding(get: { e.direction == d }, set: { if $0 { e.setDirection(d) } }))
            }
        }
        Menu(L("Image Size")) {
            ForEach(ImageSendSize.allCases) { s in
                Toggle(s.maxPixel.map { "\(L(s.title)) (\($0) px)" } ?? L(s.title),
                       isOn: Binding(get: { hub.size(composer) == s }, set: { if $0 { hub.choice[composer.id] = s } }))
            }
            Text(L("Location (GPS) data is removed from photos in every size."))
        }
        Button(L("Emoji & Symbols…")) { ComposerEmoji.open(e) }
    }
}

/// Edit menu: Emoji & Symbols and Text Direction for the focused composer.
struct ComposerEditCommands: Commands {
    var model: AppModel
    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Divider()
            Button(L("Emoji & Symbols…")) {
                let tv = ComposerEmoji.focused
                guard ComposeEditCommands.enabled(composerEditorFocused: tv != nil, contentHidden: model.trust.hidesContent) else {
                    if !model.trust.hidesContent { NSApp.orderFrontCharacterPalette(nil) } else { NSSound.beep() }
                    return
                }
                ComposerEmoji.open(tv?.editorState)
            }
            Menu(L("Text Direction")) {
                ForEach(ComposeDirection.allCases) { d in
                    Button(L(d.title)) {
                        let tv = ComposerEmoji.focused
                        guard ComposeEditCommands.enabled(composerEditorFocused: tv != nil, contentHidden: model.trust.hidesContent),
                              let e = tv?.editorState else { NSSound.beep(); return }
                        e.setDirection(d)
                    }
                }
            }
        }
    }
}

// MARK: - Export / import signatures and templates

@MainActor @Observable
final class ComposerLibraryTransferModel {
    static let shared = ComposerLibraryTransferModel()
    var status: String?
    var failed = false
    var busy = false

    func export(mail: MailModel) {
        let p = NSSavePanel()
        p.allowedContentTypes = [.json]
        p.nameFieldStringValue = ComposerLibraryTransfer.suggestedFileName()
        p.message = L("Signatures and templates, as a JSON file. Signature images are included.")
        guard p.runModal() == .OK, let url = p.url else { return }
        let store = mail.store
        let fallback = (ComposerPrefsBox.shared.fallback, TemplatesBox.shared.fallback)
        busy = true; status = nil
        Task { @MainActor in
            let result: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let prefs = store?.composerPreferences() ?? fallback.0
                    let lib = store?.templateLibrary() ?? fallback.1
                    try ComposerLibraryTransfer.encode(ComposerLibraryTransfer.export(prefs, lib)).write(to: url, options: .atomic)
                    return .success(prefs.signatures.count + lib.templates.count)
                } catch { return .failure(error) }
            }.value
            busy = false
            switch result {
            case .success(let n): status = "Exported \(n) item\(n == 1 ? "" : "s")."; failed = false
            case .failure: status = L("The export couldn't be written."); failed = true
            }
        }
    }

    func `import`(mail: MailModel) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        p.allowsMultipleSelection = false
        p.message = L("Choose a niivo signature and template export.")
        guard p.runModal() == .OK, let url = p.url else { return }
        let store = mail.store
        let fallback = (ComposerPrefsBox.shared.fallback, TemplatesBox.shared.fallback)
        busy = true; status = nil
        Task { @MainActor in
            // Read, validate, sanitise and merge off the main thread; nothing is saved unless all of it is valid.
            let result: Result<ComposerLibraryImportResult, ComposerLibraryImportError> = await Task.detached(priority: .userInitiated) {
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= ComposerLibraryTransfer.maxFileBytes else {
                    return .failure(.tooLarge)
                }
                guard let data = try? Data(contentsOf: url) else { return .failure(.notJSON) }
                do {
                    let file = try ComposerLibraryTransfer.decode(data)
                    let r = ComposerLibraryTransfer.merge(file, into: store?.composerPreferences() ?? fallback.0,
                                                          library: store?.templateLibrary() ?? fallback.1)
                    if let store, r.addedSignatures + r.addedTemplates > 0 {
                        do { try store.save(composerPreferences: r.preferences); try store.save(templateLibrary: r.library) }
                        catch { return .failure(.invalid("it couldn't be saved.")) }
                    }
                    return .success(r)
                } catch let e as ComposerLibraryImportError { return .failure(e) } catch { return .failure(.notJSON) }
            }.value
            busy = false
            switch result {
            case .success(let r):
                if store == nil { ComposerPrefsBox.shared.fallback = r.preferences; TemplatesBox.shared.fallback = r.library }
                ComposerPrefsBox.shared.revision += 1
                TemplatesBox.shared.revision += 1
                status = r.summary; failed = false
            case .failure(let e): status = e.message; failed = true
            }
        }
    }
}

/// Mail Settings → Identities → Signatures: Export… / Import….
struct ComposerLibraryTransferRow: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let m = ComposerLibraryTransferModel.shared
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                // Export writes sealed data to a plain file: the device policy's copy-out switch governs it (fail closed).
                Button(L("Export Signatures & Templates…")) { m.export(mail: app.mail) }
                    .disabled(!app.trust.effectivePolicy.allowCopyOut)
                    .help(app.trust.effectivePolicy.allowCopyOut ? "" : L("Your organisation's policy doesn't allow copying content out of niivo."))
                Button(L("Import…")) { m.import(mail: app.mail) }
                if m.busy { ProgressView().controlSize(.small) }
            }
            .disabled(m.busy || app.trust.hidesContent)
            if let s = m.status { Text(s).font(.caption).foregroundStyle(m.failed ? .red : .secondary) }
        }
    }
}
