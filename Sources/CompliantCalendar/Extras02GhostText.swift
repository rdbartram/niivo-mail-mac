import AppKit
import MailCore

// EXTRAS02: ghost-text completion in the composer body. On-device model only (OnDeviceProvider, FoundationModels);
// fully off without one, off by default (Settings › Mail › Writing suggestions). The suggestion is a grey label laid
// over the text view: it is never in the NSTextStorage, so never in `body`, the autosaved draft or the sent HTML.
// Gate / state / debounce rules: MailCore/Extras02.swift (GhostTextGate, GhostTextState, GhostDebouncer).
// Built and stub-tested through MailCore only: not clicked through in the app.

@MainActor
final class GhostTextHub {
    static let shared = GhostTextHub()

    @MainActor final class Box {
        var state = GhostTextState()
        let debounce = GhostDebouncer()
        weak var label: NSTextField?
    }
    private let boxes = NSMapTable<ComposerEditorState, Box>.weakToStrongObjects()

    private var settingOn: Bool { UserDefaults.standard.bool(forKey: GhostTextGate.settingKey) }

    private func box(_ e: ComposerEditorState) -> Box {
        if let b = boxes.object(forKey: e) { return b }
        let b = Box(); boxes.setObject(b, forKey: e); return b
    }

    // MARK: Hooks (MailRichEditor.swift / ComposeInlineAI.swift)

    /// Tab accepts, Esc (cancelOperation) dismisses; any other command (arrows, Return…) dismisses and passes on.
    func handle(_ sel: Selector, in tv: ComposerTextView) -> Bool {
        guard let e = tv.editorState, let b = boxes.object(forKey: e), b.state.isVisible else { return false }
        if sel == #selector(NSResponder.insertTab(_:)) {
            let at = b.state.anchor
            guard let s = b.state.accept() else { return false }
            hide(b)
            guard at == tv.selectedRange().location, tv.selectedRange().length == 0 else { return true }
            tv.insertText(s, replacementRange: NSRange(location: at, length: 0))
            return true
        }
        dismiss(b)
        return sel == #selector(NSResponder.cancelOperation(_:))
    }

    /// Esc handled by the composer's cancel shortcut: the suggestion goes first (true = consumed).
    func dismissIfVisible(_ e: ComposerEditorState) -> Bool {
        guard let b = boxes.object(forKey: e), b.state.isVisible else { return false }
        dismiss(b); return true
    }

    func resigned(_ tv: ComposerTextView) {
        guard let e = tv.editorState, let b = boxes.object(forKey: e) else { return }
        dismiss(b)
    }

    func selectionChanged(_ tv: ComposerTextView) {
        guard let e = tv.editorState, let b = boxes.object(forKey: e) else { return }
        b.state.observe(text: tv.string, caret: tv.selectedRange().location)
        if !b.state.isVisible { hide(b) }
    }

    /// After every edit: drop the shown suggestion, then ask again after 600 ms of quiet.
    func textChanged(_ tv: ComposerTextView) {
        guard let e = tv.editorState else { return }
        if let b = boxes.object(forKey: e) { b.state.dismiss(); hide(b); b.debounce.cancel() }
        guard settingOn, OnDeviceProvider.isAvailable, eligible(tv) else { return }
        let b = box(e)
        b.debounce.poke { [weak self, weak tv] g in
            guard let self, let tv else { return }
            await self.suggest(tv, box: b, generation: g)
        }
    }

    // MARK: Request

    private func eligible(_ tv: ComposerTextView) -> Bool {
        guard tv.window?.firstResponder === tv, !tv.hasMarkedText() else { return false }
        let r = tv.selectedRange(), ns = tv.string as NSString
        guard r.length == 0, r.location > 0, r.location <= ns.length else { return false }
        // Only at the end of a line (mid-line suggestions would hide the text after the caret).
        if r.location < ns.length, let ch = Unicode.Scalar(ns.character(at: r.location)), !CharacterSet.newlines.contains(ch) { return false }
        return true
    }

    private func suggest(_ tv: ComposerTextView, box b: Box, generation g: Int) async {
        guard let e = tv.editorState, let mail = MentionHub.shared.mail, eligible(tv),
              let c = mail.openComposers.first(where: { $0.editor === e }), mail.isFocusedDraft(c) else { return }   // MULTI-ACCOUNT step 5 (A5)
        if MentionHub.shared.box(for: c).isOpen { return }
        let ai = mail.ai, t = ai.trustPolicy
        let allowed = t.allowedAIProviders.map { Set($0.compactMap(AIProviderID.init(rawValue:))) }
        let gate = AIGatePolicy(engine: mail.compliance, cloudAccess: .off,   // never cloud
                                onDeviceAccess: AIOrgAccess(trustRawValue: t.effectiveOnDeviceAIAccess.rawValue), allowedProviders: allowed)
        let original = c.original
        let mb = original.flatMap { mail.store?.mailbox(forFolder: $0.folderId) } ?? "me"
        let decision = GhostTextGate.decide(enabled: settingOn, aiChoiceOff: ai.settings.choice == .off,
                                            locked: ai.app?.trust.hidesContent ?? true, onDeviceAvailable: OnDeviceProvider.isAvailable,
                                            gate: gate, draftLabelId: c.labelId, original: original, originalMailbox: mb)
        guard case .on(let quoteOK) = decision else { return }
        let text = tv.string, caret = tv.selectedRange().location
        let before = (text as NSString).substring(to: caret)
        let store = mail.store, oid = original?.id
        let quote: String? = quoteOK && oid != nil && store != nil
            ? await Task.detached { (try? store!.bodyText(messageId: oid!)).map { String($0.prefix(GhostTextGate.quoteChars)) } }.value
            : nil
        guard b.debounce.isCurrent(g) else { return }
        let prompt = GhostTextGate.prompt(draftBeforeCursor: before, quote: quote)
        let raw: String? = await Task.detached {
            try? await OnDeviceProvider().complete(system: GhostTextGate.system, user: prompt, maxTokens: 24)
        }.value
        // Stale (typed, moved, locked or gate changed meanwhile): drop silently.
        guard b.debounce.isCurrent(g), ai.app?.trust.hidesContent == false, tv.editorState === e else { return }
        b.state.offer(raw.flatMap { GhostTextGate.clean($0, after: before) }, text: tv.string, caret: tv.selectedRange().location,
                      askedText: text, askedCaret: caret)
        if let s = b.state.suggestion { show(s, in: tv, box: b) }
    }

    // MARK: Display (an overlay label, never text)

    private func show(_ s: String, in tv: ComposerTextView, box b: Box) {
        let caret = tv.selectedRange().location
        guard let w = tv.window else { return }
        var r = tv.firstRect(forCharacterRange: NSRange(location: caret, length: 0), actualRange: nil)
        r = tv.convert(w.convertFromScreen(r), from: nil)
        let label = b.label ?? {
            let l = NSTextField(labelWithString: "")
            l.textColor = .tertiaryLabelColor
            l.lineBreakMode = .byTruncatingTail
            l.maximumNumberOfLines = 1
            l.setAccessibilityElement(false)
            tv.addSubview(l)
            b.label = l
            return l
        }()
        label.font = (tv.typingAttributes[.font] as? NSFont) ?? tv.font
        label.stringValue = s
        label.sizeToFit()
        let maxW = max(0, tv.bounds.width - r.maxX - tv.textContainerInset.width - 4)
        label.frame = NSRect(x: r.maxX, y: r.minY, width: min(label.frame.width, maxW), height: max(label.frame.height, r.height))
        label.isHidden = maxW < 20
        NSAccessibility.post(element: tv, notification: .announcementRequested,
                             userInfo: [.announcement: L("Suggestion: %@. Press Tab to accept.", s), .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    private func hide(_ b: Box) { b.label?.isHidden = true; b.label?.stringValue = "" }
    private func dismiss(_ b: Box) { b.state.dismiss(); b.debounce.cancel(); hide(b) }
}
