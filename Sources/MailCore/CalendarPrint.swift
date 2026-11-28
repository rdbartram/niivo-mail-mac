import Foundation
import CalendarCore

// Print the visible calendar range. The per-event decision is here (pure, tested); the app renders `CalendarPrintDoc`
// with a print-only view through NSPrintOperation.
//
// * The device's print rule off → nothing prints (`refusal`).
// * Each event's ContentPolicy decides what of it reaches paper: PRINT right → title + location; no PRINT right,
//   private (redacted), unknown label or encrypted → a time-only "Busy" line. Nothing else of it is printed.
// * The label header / footer markings of everything printed with details go on the page.

public struct CalendarPrintItem: Sendable, Hashable {
    public enum Kind: String, Sendable { case full, busyOnly, privateItem }
    public var time: String
    public var title: String
    public var detail: String?
    public var label: String?
    public var kind: Kind
}

public struct CalendarPrintDay: Sendable, Hashable {
    public var title: String
    public var items: [CalendarPrintItem]
}

public struct CalendarPrintDoc: Sendable {
    public var title: String
    public var days: [CalendarPrintDay]
    public var headerMarkings: [String]
    public var footerMarkings: [String]
    public var withheld: Int
}

public enum CalendarPrint {
    public static func refusal(devicePrint: Bool) -> String? {
        devicePrint ? nil : "Printing is blocked by this Mac's trust policy."
    }

    /// What of one event may be printed.
    public static func kind(_ p: ContentPolicy) -> CalendarPrintItem.Kind {
        if p.redactDetails { return .privateItem }
        if case .unknown = p.labelState { return .busyOnly }
        if p.bodyIsProtected || !p.allowPrint { return .busyOnly }
        return .full
    }

    public static func build(title: String, events: [CalendarEvent], interval: DateInterval,
                             policy: (CalendarEvent) -> ContentPolicy, format: MailRegionalFormat,
                             calendar: Calendar = .current) -> CalendarPrintDoc {
        var days: [CalendarPrintDay] = [], heads: [String] = [], feet: [String] = [], withheld = 0
        var seen = Set<String>()
        for s in CalendarRanges.agendaSections(events, interval: interval, calendar: calendar) {
            var items: [CalendarPrintItem] = []
            for e in s.events {
                let p = policy(e), k = kind(p)
                let time = e.isAllDay ? "All day" : format.shortTime(e.start) + " – " + format.shortTime(e.end)
                switch k {
                case .full:
                    let key = e.id + "\(s.day.timeIntervalSince1970)"
                    if seen.insert(key).inserted {
                        if let h = p.headerMarking, !heads.contains(h) { heads.append(h) }
                        if let f = p.footerMarking, !feet.contains(f) { feet.append(f) }
                    }
                    items.append(CalendarPrintItem(time: time, title: e.subject.isEmpty ? "(No title)" : e.subject,
                                                   detail: e.location.flatMap { $0.isEmpty ? nil : $0 }, label: p.label?.name, kind: .full))
                case .busyOnly:
                    withheld += 1
                    items.append(CalendarPrintItem(time: time, title: "Busy", detail: nil, label: nil, kind: .busyOnly))
                case .privateItem:
                    withheld += 1
                    items.append(CalendarPrintItem(time: time, title: "Private appointment", detail: nil, label: nil, kind: .privateItem))
                }
            }
            days.append(CalendarPrintDay(title: format.dayTitle(s.day), items: items))
        }
        return CalendarPrintDoc(title: title, days: days, headerMarkings: heads, footerMarkings: feet, withheld: withheld)
    }
}
