import Foundation
import CalendarCore

/// CAL02: a read-only Birthdays overlay from Outlook contacts' `birthday`. Memory only, like the contacts themselves;
/// all-day, free, `overlay:` ids (never sent to Graph). Without Contacts consent there are no contacts, so no events.
public enum BirthdayCalendar {
    public static let calendarId = "overlay:birthdays"

    /// Graph `birthday` ("1985-03-01T11:59:00Z", "1985-03-01T00:00:00Z", "1985-03-01") → month / day (+ year when it
    /// isn't a placeholder year: Outlook uses 1604 / 1601 for "no year").
    public static func parse(_ s: String?) -> DateComponents? {
        guard let s, s.count >= 10 else { return nil }
        let p = s.prefix(10).split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]), (1...12).contains(m), (1...31).contains(d) else { return nil }
        var c = DateComponents(month: m, day: d)
        if y > 1700 { c.year = y }
        return c
    }

    /// Events for the contacts with a birthday that fall in `interval` (display calendar). 29 Feb → 28 Feb in
    /// common years. One event per contact per year; duplicate contacts (same name + date) collapse.
    public static func events(_ contacts: [Contact], in interval: DateInterval, calendar: Calendar = .current) -> [CalendarEvent] {
        let y0 = calendar.component(.year, from: interval.start), y1 = calendar.component(.year, from: interval.end)
        var out: [CalendarEvent] = [], seen = Set<String>()
        for c in contacts {
            guard let b = c.birthday, let m = b.month, let d = b.day else { continue }
            let name = c.bestName
            for y in y0...max(y0, y1) {
                var day = d
                if m == 2, d == 29, !(y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)) { day = 28 }
                guard let s = calendar.date(from: DateComponents(year: y, month: m, day: day)),
                      let e = calendar.date(byAdding: .day, value: 1, to: s), e > interval.start, s < interval.end else { continue }
                let key = "\(name.lowercased())|\(y)-\(m)-\(d)"
                guard seen.insert(key).inserted else { continue }
                var subject = name + "’s birthday"
                if let by = b.year, y > by { subject += " (\(y - by))" }
                out.append(CalendarEvent(id: "overlay:birthday:" + stableId(c.id.isEmpty ? key : c.id) + ":\(y)", calendarId: calendarId,
                                         subject: subject, start: s, end: e, isAllDay: true, showAs: .free, isOrganizer: false))
            }
        }
        return out
    }

    static func stableId(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}
