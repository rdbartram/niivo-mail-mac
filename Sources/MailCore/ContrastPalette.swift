import Foundation

// PLATFORM02-HOOK: niivo palette values for normal and Increase Contrast, plus the WCAG 2.x contrast ratio, so the
// high-contrast tokens are checked by CoreSelfTest (the app's NiivoTheme reads these values; UI-free here).
// Targets under Increase Contrast, against ground / card / soft of the same appearance: text (ink, muted, accentInk)
// ≥ 7:1 (AAA), secondary text (guide) and danger ≥ 4.5:1, separators (hair, hair2) ≥ 3:1 (non-text, WCAG 1.4.11).

public enum NiivoPalette {
    public struct Token: Sendable, Hashable {
        public var light: UInt32, dark: UInt32, hcLight: UInt32, hcDark: UInt32
        public init(_ light: UInt32, _ dark: UInt32, hc hcLight: UInt32, _ hcDark: UInt32) {
            self.light = light; self.dark = dark; self.hcLight = hcLight; self.hcDark = hcDark
        }
        public func value(dark isDark: Bool, highContrast: Bool) -> UInt32 {
            switch (isDark, highContrast) {
            case (false, false): light
            case (true, false): dark
            case (false, true): hcLight
            case (true, true): hcDark
            }
        }
    }

    // Surfaces keep their values (contrast comes from the foreground); the card gains a stronger edge via hair.
    public static let ground     = Token(0xF2F1EF, 0x0C0C0C, hc: 0xF2F1EF, 0x0C0C0C)
    public static let card       = Token(0xFFFFFF, 0x111111, hc: 0xFFFFFF, 0x111111)
    public static let soft       = Token(0xE9E8E4, 0x161614, hc: 0xE9E8E4, 0x161614)
    public static let ink        = Token(0x111111, 0xF2F1EF, hc: 0x000000, 0xFFFFFF)
    public static let muted      = Token(0x6E6E6A, 0x8A8A86, hc: 0x3D3D3A, 0xC8C8C4)
    public static let guide      = Token(0x9D9C9B, 0x6D6C6B, hc: 0x55554F, 0xA6A6A2)
    public static let hair       = Token(0xD8D7D3, 0x2A2A28, hc: 0x7F7E7A, 0x75746F)
    public static let hair2      = Token(0xC9C8C4, 0x3A3A38, hc: 0x6E6D69, 0x8C8B86)
    public static let accentInk  = Token(0x006E88, 0x00D0FF, hc: 0x004A5C, 0x5FE3FF)
    public static let accentFill = Token(0x00D0FF, 0x00D0FF, hc: 0x00D0FF, 0x00D0FF)
    public static let accentSoft = Token(0xCEECF1, 0x0A272E, hc: 0xB4E3EC, 0x0F3A44)
    public static let onAccent   = Token(0x0C0C0C, 0x0C0C0C, hc: 0x000000, 0x000000)
    public static let danger     = Token(0xE7000B, 0xFF6467, hc: 0xA80008, 0xFF8F91)

    public static var surfaces: [Token] { [ground, card, soft] }

    /// Minimum ratio each foreground token must reach under Increase Contrast.
    public static let targets: [(name: String, token: Token, min: Double)] = [
        ("ink", ink, 7), ("muted", muted, 7), ("accentInk", accentInk, 7), ("guide", guide, 4.5), ("danger", danger, 4.5),
        ("hair", hair, 3), ("hair2", hair2, 3),
    ]

    /// WCAG relative luminance of 0xRRGGBB.
    public static func luminance(_ rgb: UInt32) -> Double {
        func ch(_ shift: UInt32) -> Double {
            let c = Double((rgb >> shift) & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * ch(16) + 0.7152 * ch(8) + 0.0722 * ch(0)
    }

    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Worst ratio of `t` against every surface of one appearance.
    public static func worstContrast(_ t: Token, dark: Bool, highContrast: Bool) -> Double {
        surfaces.map { contrast(t.value(dark: dark, highContrast: highContrast), $0.value(dark: dark, highContrast: highContrast)) }.min() ?? 0
    }
}
