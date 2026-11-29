import Foundation

// UI02: customisable mail toolbar. Which message actions the toolbar shows, in which order. Device-local
// (UserDefaults, raw action names only: no mail content). The app renders it (CompliantCalendar/UI02Toolbar.swift) in
// both skins: the classic window toolbar (MailToolbar) and the niivo header (MailHeaderBar). Same pattern as the swipe /
// hover-strip actions (MailViewPreferences): unknown and duplicate raw values are dropped on load.

/// A message action the toolbar can show. Symbols / labels / gating live in the app.
public enum MailToolbarAction: String, CaseIterable, Sendable, Codable, Identifiable {
    case reply, replyAll, forward, archive, delete, move, flag, toggleRead, categorise, snooze, print, rules, ai
    public var id: String { rawValue }
}

public struct MailToolbarLayout: Equatable, Sendable {
    /// What an untouched install shows: the toolbar as it was before it became customisable.
    public static let defaultActions: [MailToolbarAction] = [.reply, .archive, .delete, .flag, .snooze]
    public static let key = "mail.toolbarActions"

    /// Shown, in display order. May be empty (the fixed items — new message, search, settings — always stay).
    public private(set) var actions: [MailToolbarAction]

    public init(_ actions: [MailToolbarAction] = MailToolbarLayout.defaultActions) {
        var seen = Set<MailToolbarAction>()
        self.actions = actions.filter { seen.insert($0).inserted }
    }

    /// Not shown, in catalogue order (the "Add" list of the customise sheet).
    public var available: [MailToolbarAction] { MailToolbarAction.allCases.filter { !actions.contains($0) } }
    public var isDefault: Bool { actions == Self.defaultActions }

    /// Appends (or inserts at `index`); no-op when already shown.
    public mutating func add(_ a: MailToolbarAction, at index: Int? = nil) {
        guard !actions.contains(a) else { return }
        let i = min(max(index ?? actions.count, 0), actions.count)
        actions.insert(a, at: i)
    }

    public mutating func remove(_ a: MailToolbarAction) { actions.removeAll { $0 == a } }

    /// One step left (`-1`) or right (`+1`); clamped.
    public mutating func move(_ a: MailToolbarAction, by delta: Int) {
        guard let i = actions.firstIndex(of: a) else { return }
        let j = min(max(i + delta, 0), actions.count - 1)
        guard i != j else { return }
        actions.remove(at: i)
        actions.insert(a, at: j)
    }

    /// SwiftUI `onMove` semantics (destination is an index in the list before removal).
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().filter { $0 >= 0 && $0 < actions.count }.map { actions[$0] }
        guard !moving.isEmpty else { return }
        let before = source.filter { $0 < destination }.count
        var rest = actions
        for i in source.sorted(by: >) where i >= 0 && i < rest.count { rest.remove(at: i) }
        let at = min(max(destination - before, 0), rest.count)
        rest.insert(contentsOf: moving, at: at)
        actions = rest
    }

    public mutating func reset() { actions = Self.defaultActions }

    public static func load(_ d: UserDefaults = .standard) -> MailToolbarLayout {
        guard let raw = d.stringArray(forKey: key) else { return MailToolbarLayout() }
        return MailToolbarLayout(raw.compactMap(MailToolbarAction.init(rawValue:)))
    }

    public func save(_ d: UserDefaults = .standard) {
        if isDefault { d.removeObject(forKey: Self.key) } else { d.set(actions.map(\.rawValue), forKey: Self.key) }
    }
}
