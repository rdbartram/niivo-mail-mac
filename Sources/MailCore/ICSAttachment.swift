import Foundation
import CalendarCore

/// CAL02: opening an .ics mail attachment in the calendar's import preview. Unlabelled mail: the attachment's `.preview`
/// right (the content stays in the app). Labelled mail: the `.save` right as well — the events land unlabelled in a
/// calendar, which is no more than saving the file and importing it (File ▸ Import), so the same rights must allow it.
public enum ICSAttachment {
    public static func isICS(name: String, contentType: String) -> Bool {
        name.lowercased().hasSuffix(".ics") || contentType.lowercased().hasPrefix("text/calendar")
    }

    public static func refusal(_ p: ContentPolicy, device: AttachmentDeviceRules) -> String? {
        if let why = AttachmentRights.check(.preview, policy: p, device: device) { return why }
        if p.label != nil, let why = AttachmentRights.check(.save, policy: p, device: device) {
            return "Events from labelled mail lose the label, so this needs the same rights as saving the file: " + why
        }
        return nil
    }
}
