import AppKit

/// Opens online-meeting links in the native client when it's installed, instead of bouncing through a browser.
enum MeetingLauncher {
    /// Teams → msteams:, Zoom → zoommtg:, others stay https (their desktop apps catch the web link).
    static func nativeURL(for url: URL) -> URL? { MeetingLink.nativeURL(for: url) }

    static func handlerName(for url: URL) -> String {
        let target = nativeURL(for: url).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil ? $0 : nil } ?? url
        return NSWorkspace.shared.urlForApplication(toOpen: target)?.deletingPathExtension().lastPathComponent ?? L("the browser")
    }

    static func hasNativeClient(for url: URL) -> Bool {
        nativeURL(for: url).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) } != nil
    }

    @MainActor static func join(_ url: URL) {
        let native = nativeURL(for: url).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil ? $0 : nil }
        let target = native ?? url
        log("join → \(target.scheme ?? "?") via \(NSWorkspace.shared.urlForApplication(toOpen: target)?.lastPathComponent ?? "no handler")")
        NSWorkspace.shared.open(target, configuration: NSWorkspace.OpenConfiguration()) { app, error in
            if let error {
                log("join failed: \(error.localizedDescription) — falling back to browser")
                if native != nil { Task { @MainActor in NSWorkspace.shared.open(url) } }
            } else {
                log("join opened \(app?.bundleIdentifier ?? "?")")
            }
        }
    }

    private static func log(_ s: String) { FileHandle.standardError.write(Data("[MeetingLauncher] \(s)\n".utf8)) }
}

import SwiftUI
import CalendarCore

extension View {
    /// Double-click opens the event (the editor when you may edit it, otherwise its details); it never joins.
    /// Right-click offers Open, Join, the invite replies, Edit, Delete / Cancel and Outlook on the web.
    /// Join and the web link aren't offered when the policy redacts the item (private on someone else's calendar,
    /// unknown label); edit / remove / reply use the inspector's gates (`canEdit`, `canRemove`, `EventRSVPButtons.target`).
    func meetingActions(_ e: CalendarEvent, _ policy: ContentPolicy) -> some View {
        modifier(EventActions(event: e, policy: policy))
    }
}

private struct EventActions: ViewModifier {
    @Environment(AppModel.self) private var model
    var event: CalendarEvent
    var policy: ContentPolicy

    func body(content: Content) -> some View {
        content
            .onTapGesture(count: 2) { model.open(event) }
            .contextMenu { EventContextMenu(event: event, policy: policy) }
    }
}

/// Native NSMenu items for an event block (week, schedule, month, agenda).
struct EventContextMenu: View {
    @Environment(AppModel.self) private var model
    var event: CalendarEvent
    var policy: ContentPolicy

    var body: some View {
        let join = policy.redactDetails ? nil : event.onlineMeetingURL
        let web = policy.redactDetails ? nil : event.webLink
        let rsvp = EventRSVPButtons.target(event, model)
        let canEdit = model.canEdit(event), canRemove = model.canRemove(event)
        Button { model.open(event) } label: { Label(L("Open"), systemImage: "doc.text.magnifyingglass") }
        if let join { Button { MeetingLauncher.join(join) } label: { Label(L("Join %@", MeetingProvider(url: join).displayName), systemImage: "video.fill") } }
        if let t = rsvp {
            Divider()
            Button { model.selectedEventId = event.id; RSVPState.shared.begin(t, response: .accept) } label: {
                Label(L("Accept"), systemImage: mark("accepted", "checkmark.circle"))
            }
            Button { model.selectedEventId = event.id; RSVPState.shared.begin(t, response: .tentativelyAccept) } label: {
                Label(L("Tentative"), systemImage: mark("tentativelyAccepted", "questionmark.circle"))
            }
            // Decline goes through the remove sheet, like the inspector's Decline (comment, this one / whole series).
            Button { model.askRemove(event) } label: { Label(L("Decline"), systemImage: mark("declined", "xmark.circle")) }
            Button { model.selectedEventId = event.id; RSVPState.shared.begin(t, response: .tentativelyAccept, propose: true) } label: {
                Label(L("Propose New Time"), systemImage: "clock.arrow.2.circlepath")
            }
        }
        if canEdit || (canRemove && rsvp == nil) { Divider() }
        if canEdit { Button { model.edit(event) } label: { Label(L("Edit…"), systemImage: "pencil") } }
        if canRemove, rsvp == nil {   // an attendee's Decline is already in the reply group above
            let mode = model.removeMode(for: event)
            Button(role: .destructive) { model.askRemove(event) } label: {
                Label(mode == .cancel ? L("Cancel Meeting") : (mode == .decline ? L("Decline") : L("Delete")),
                      systemImage: mode == .delete ? "trash" : "xmark.circle")
            }
        }
        if let web {
            Divider()
            Button { NSWorkspace.shared.open(web) } label: { Label(L("Open in Outlook on the web"), systemImage: "safari") }
        }
    }

    /// A filled checkmark on the reply already given.
    private func mark(_ status: String, _ symbol: String) -> String { event.myResponse == status ? "checkmark.circle.fill" : symbol }
}
