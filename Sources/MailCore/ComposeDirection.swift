import Foundation

// COMPOSE02: base writing direction of a draft (Arabic, Hebrew, Persian, Urdu…) and the composer's Edit-menu rules.
// Automatic follows the content like HTML's `dir="auto"`: the first strong character decides (Unicode Bidi P2/P3).
// The sent HTML carries the direction on the composer's own wrapper only when it is right-to-left or forced, so
// left-to-right mail stays byte-identical to before.

public enum ComposeDirection: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case auto, leftToRight, rightToLeft
    public var id: String { rawValue }
    public var title: String {
        switch self { case .auto: "Automatic"; case .leftToRight: "Left to Right"; case .rightToLeft: "Right to Left" }
    }

    /// Strong right-to-left scripts: Hebrew, Arabic, Syriac, Thaana, NKo, Samaritan, Mandaic, Arabic presentation forms.
    static func isStrongRTL(_ v: UInt32) -> Bool {
        (0x0590...0x08FF).contains(v) || (0xFB1D...0xFDFF).contains(v) || (0xFE70...0xFEFF).contains(v)
            || (0x10800...0x10FFF).contains(v) || (0x1E800...0x1EFFF).contains(v)
    }

    /// First strong character of `text`: true = right-to-left, false = left-to-right, nil = none (digits, emoji…).
    public static func firstStrongIsRTL(_ text: String) -> Bool? {
        for s in text.unicodeScalars {
            if isStrongRTL(s.value) { return true }
            if s.properties.isAlphabetic { return false }
        }
        return nil
    }

    /// The direction the message is sent with.
    public func resolved(for text: String) -> ComposeDirection {
        switch self {
        case .auto: Self.firstStrongIsRTL(text) == true ? .rightToLeft : .leftToRight
        default: self
        }
    }

    /// `dir` value for the composer's wrapper, nil = none (left to right, not forced).
    public func htmlDir(for text: String) -> String? {
        switch self {
        case .auto: resolved(for: text) == .rightToLeft ? "rtl" : nil
        case .leftToRight: "ltr"
        case .rightToLeft: "rtl"
        }
    }

    /// Adds `dir` to the `<div id="niivo-compose">` that `RichHTML.html` opens with (the rest is untouched).
    public static func apply(_ dir: String?, toComposeHTML html: String) -> String {
        guard let dir else { return html }
        let open = "<div id=\"\(RichHTML.composeMarker)\">"
        guard html.hasPrefix(open) else { return html }
        return "<div id=\"\(RichHTML.composeMarker)\" dir=\"\(dir)\" style=\"direction:\(dir)\">" + html.dropFirst(open.count)
    }

    /// A reopened draft's direction, read from our wrapper (nil = not stated → automatic).
    public static func stated(in html: String) -> ComposeDirection? {
        guard let r = html.range(of: "<div[^>]*\\bid\\s*=\\s*[\"']?(x_)?\(RichHTML.composeMarker)[\"']?[^>]*>",
                                 options: [.regularExpression, .caseInsensitive]) else { return nil }
        let tag = html[r].lowercased()
        if tag.contains("dir=\"rtl\"") || tag.contains("dir=rtl") { return .rightToLeft }
        if tag.contains("dir=\"ltr\"") || tag.contains("dir=ltr") { return .leftToRight }
        return nil
    }
}

public extension ComposeDirection {
    /// Direction for a reopened draft: what the wrapper states, except that a stated direction automatic would pick
    /// anyway stays Automatic (a draft saved as Automatic with Hebrew text isn't forced on reopen).
    static func reopened(stated: ComposeDirection?, text: String) -> ComposeDirection {
        guard let stated, stated != ComposeDirection.auto.resolved(for: text) else { return .auto }
        return stated
    }
}

/// Edit ▸ Emoji & Symbols and Edit ▸ Text Direction act on the composer editor that has focus; elsewhere they're off
/// (the system palette still works in any text field via ⌃⌘Space).
public enum ComposeEditCommands {
    public static func enabled(composerEditorFocused: Bool, contentHidden: Bool) -> Bool { composerEditorFocused && !contentHidden }
}
