import SwiftUI
import AppKit

// Secondary windows (People, Person, Tasks, Loop, Search, When, Deep, Train Triage) come to the front with focus
// every time they're opened, also when they're already open behind the main window. `openWindow` alone ordered a
// new window in but left the main window key when the click came from it (a hover card or popover closing hands key
// back to the main window), and an existing window behind the main one stayed behind.
//
// Every open goes through `WindowFront.open`, which activates the app, opens the scene and bumps a per-id token. The
// scene root carries `.raisesWhenOpened(id)`: an anchor view that raises ITS OWN window when it first lands in one
// and whenever the token changes. No lookup by window identifier, so it works for a window SwiftUI creates later.
// Only scene roots carry the anchor (never the Desk tiles, which live in the main window).

@MainActor @Observable
final class WindowFront {
    static let shared = WindowFront()
    private var tokens: [String: Int] = [:]

    func token(_ id: String) -> Int { tokens[id] ?? 0 }

    func open(_ id: String, _ openWindow: OpenWindowAction) {
        NSApp.activate()
        openWindow(id: id)
        tokens[id, default: 0] += 1
    }
}

private struct WindowFrontAnchor: NSViewRepresentable {
    var token: Int
    func makeNSView(context: Context) -> AnchorView { let v = AnchorView(); v.token = token; return v }
    func updateNSView(_ v: AnchorView, context: Context) {
        guard v.token != token else { return }
        v.token = token
        v.raise()
    }

    final class AnchorView: NSView {
        var token = 0
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { raise() }
        }
        /// Now and once more a moment later: a closing hover card / popover or the menu that sent the command can
        /// hand key back to the main window after the first pass.
        func raise() {
            for delay in [0.0, 0.15] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let w = self?.window else { return }
                    if w.isMiniaturized { w.deminiaturize(nil) }
                    if !NSApp.isActive { NSApp.activate() }
                    if !w.isKeyWindow || delay == 0 { w.makeKeyAndOrderFront(nil) }
                }
            }
        }
    }
}

extension View {
    /// Scene roots only: this window comes forward and becomes key whenever `WindowFront.open(id, …)` runs.
    func raisesWhenOpened(_ id: String) -> some View {
        background(WindowFrontTracker(id: id))
    }
}

/// Its own view so the token is read (and observed) in a view body, not in the Scene's content closure.
private struct WindowFrontTracker: View {
    var id: String
    var body: some View { WindowFrontAnchor(token: WindowFront.shared.token(id)).frame(width: 0, height: 0).accessibilityHidden(true) }
}
