import Foundation

// Read-only overlay calendars: built-in public-holiday sets (generated in code, no bundle resources) and subscribed
// .ics feeds. They're never written to Exchange and never stored: events are made in memory for the visible range and
// added to what's on screen. Ids start with `overlay:` so nothing takes them for Graph ids.

public enum HolidayRegion: String, CaseIterable, Codable, Sendable, Identifiable {
    case ch = "CH", de = "DE", fr = "FR", it = "IT", gb = "GB"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .ch: "Switzerland (national)"
        case .de: "Germany (national)"
        case .fr: "France"
        case .it: "Italy"
        case .gb: "United Kingdom (England & Wales)"
        }
    }
    public var calendarId: String { "overlay:holidays:" + rawValue }
}

public struct Holiday: Sendable, Hashable {
    public var region: HolidayRegion
    public var name: String
    /// Year / month / day (a date, not an instant).
    public var year: Int, month: Int, day: Int
}

public enum OverlayCalendar {
    public static let idPrefix = "overlay:"
    public static func isOverlay(_ e: CalendarEvent) -> Bool { e.id.hasPrefix(idPrefix) || e.calendarId.hasPrefix(idPrefix) }
    public static func isOverlay(calendarId: String) -> Bool { calendarId.hasPrefix(idPrefix) }
}

public enum HolidayCalendars {
    /// Gregorian Easter Sunday (anonymous Gregorian algorithm).
    public static func easter(_ y: Int) -> (month: Int, day: Int) {
        let a = y % 19, b = y / 100, c = y % 100, d = b / 4, e = b % 4, f = (b + 8) / 25, g = (b - f + 1) / 3
        let h = (19 * a + b - d - g + 15) % 30, i = c / 4, k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7
        let m = (a + 11 * h + 22 * l) / 451
        return ((h + l - 7 * m + 114) / 31, ((h + l - 7 * m + 114) % 31) + 1)
    }

    /// National public holidays for one region and year. CH and DE: nationwide days only (cantonal / Land holidays
    /// differ and aren't included). GB: England & Wales bank holidays with weekend substitutes; one-off royal days and
    /// moved early-May holidays aren't modelled.
    public static func holidays(_ r: HolidayRegion, year y: Int) -> [Holiday] {
        var g = Calendar(identifier: .gregorian); g.timeZone = TimeZone(identifier: "UTC")!
        let e = easter(y)
        let es = g.date(from: DateComponents(year: y, month: e.month, day: e.day))!
        func rel(_ days: Int, _ name: String) -> Holiday {
            let d = g.date(byAdding: .day, value: days, to: es)!
            let c = g.dateComponents([.year, .month, .day], from: d)
            return Holiday(region: r, name: name, year: c.year!, month: c.month!, day: c.day!)
        }
        func fix(_ m: Int, _ d: Int, _ name: String) -> Holiday { Holiday(region: r, name: name, year: y, month: m, day: d) }
        func weekday(_ m: Int, _ d: Int) -> Int { g.component(.weekday, from: g.date(from: DateComponents(year: y, month: m, day: d))!) }
        /// n-th (1-based; -1 = last) Monday of a month.
        func monday(_ m: Int, _ n: Int, _ name: String) -> Holiday {
            let days = g.range(of: .day, in: .month, for: g.date(from: DateComponents(year: y, month: m, day: 1))!)!.count
            let mondays = (1...days).filter { weekday(m, $0) == 2 }
            return fix(m, n > 0 ? mondays[n - 1] : mondays[mondays.count + n], name)
        }
        switch r {
        case .ch:
            return [fix(1, 1, "Neujahr"), fix(1, 2, "Berchtoldstag"), rel(-2, "Karfreitag"), rel(1, "Ostermontag"),
                    rel(39, "Auffahrt"), rel(50, "Pfingstmontag"), fix(8, 1, "Bundesfeier"),
                    fix(12, 25, "Weihnachten"), fix(12, 26, "Stephanstag")]
        case .de:
            return [fix(1, 1, "Neujahr"), rel(-2, "Karfreitag"), rel(1, "Ostermontag"), fix(5, 1, "Tag der Arbeit"),
                    rel(39, "Christi Himmelfahrt"), rel(50, "Pfingstmontag"), fix(10, 3, "Tag der Deutschen Einheit"),
                    fix(12, 25, "1. Weihnachtstag"), fix(12, 26, "2. Weihnachtstag")]
        case .fr:
            return [fix(1, 1, "Jour de l’an"), rel(1, "Lundi de Pâques"), fix(5, 1, "Fête du Travail"), fix(5, 8, "Victoire 1945"),
                    rel(39, "Ascension"), rel(50, "Lundi de Pentecôte"), fix(7, 14, "Fête nationale"), fix(8, 15, "Assomption"),
                    fix(11, 1, "Toussaint"), fix(11, 11, "Armistice 1918"), fix(12, 25, "Noël")]
        case .it:
            return [fix(1, 1, "Capodanno"), fix(1, 6, "Epifania"), rel(1, "Lunedì dell’Angelo"), fix(4, 25, "Festa della Liberazione"),
                    fix(5, 1, "Festa del Lavoro"), fix(6, 2, "Festa della Repubblica"), fix(8, 15, "Ferragosto"),
                    fix(11, 1, "Ognissanti"), fix(12, 8, "Immacolata Concezione"), fix(12, 25, "Natale"), fix(12, 26, "Santo Stefano")]
        case .gb:
            var out: [Holiday] = []
            // New Year: Sat/Sun → Monday.
            let ny = weekday(1, 1)
            out.append(fix(1, ny == 7 ? 3 : (ny == 1 ? 2 : 1), ny == 1 || ny == 7 ? "New Year’s Day (substitute)" : "New Year’s Day"))
            out += [rel(-2, "Good Friday"), rel(1, "Easter Monday"), monday(5, 1, "Early May bank holiday"),
                    monday(5, -1, "Spring bank holiday"), monday(8, -1, "Summer bank holiday")]
            // Christmas / Boxing Day with substitutes.
            switch weekday(12, 25) {
            case 7: out += [fix(12, 27, "Christmas Day (substitute)"), fix(12, 28, "Boxing Day (substitute)")]   // Sat
            case 1: out += [fix(12, 26, "Boxing Day"), fix(12, 27, "Christmas Day (substitute)")]                 // Sun
            case 6: out += [fix(12, 25, "Christmas Day"), fix(12, 28, "Boxing Day (substitute)")]                 // Fri
            default: out += [fix(12, 25, "Christmas Day"), fix(12, 26, "Boxing Day")]
            }
            return out
        }
    }

    /// Overlay events for the regions in `interval`: all-day, free, read-only, one calendar per region.
    /// `calendar` is the display calendar (all-day dates are its local midnights, like synced all-day events).
    public static func events(regions: [HolidayRegion], in interval: DateInterval, calendar: Calendar = .current) -> [CalendarEvent] {
        guard !regions.isEmpty else { return [] }
        let y0 = calendar.component(.year, from: interval.start), y1 = calendar.component(.year, from: interval.end)
        var out: [CalendarEvent] = []
        for r in regions {
            for y in y0...max(y0, y1) {
                for h in holidays(r, year: y) {
                    guard let s = calendar.date(from: DateComponents(year: h.year, month: h.month, day: h.day)),
                          let e = calendar.date(byAdding: .day, value: 1, to: s), e > interval.start, s < interval.end else { continue }
                    out.append(CalendarEvent(id: String(format: "overlay:holiday:%@:%04d-%02d-%02d", r.rawValue, h.year, h.month, h.day),
                                             calendarId: r.calendarId, subject: h.name, start: s, end: e, isAllDay: true,
                                             showAs: .free, isOrganizer: false))
                }
            }
        }
        return out
    }
}

// MARK: - Subscribed .ics feeds

public enum ICSSubscription {
    /// Only https (webcal:// is https). nil for anything else (http, file, data …).
    public static func normalisedURL(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("webcal://") { t = "https://" + t.dropFirst("webcal://".count) }
        guard let u = URL(string: t), u.scheme?.lowercased() == "https", let h = u.host, !h.isEmpty else { return nil }
        return u
    }

    /// Stable overlay calendar id for a feed (no URL in it: subscribe links often carry a secret token).
    public static func calendarId(for url: URL) -> String { "overlay:ics:" + fnv(url.absoluteString) }

    static func fnv(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// Feed events inside `interval`. Simple recurrences (daily / weekly / monthly / yearly, no COUNT / UNTIL /
    /// INTERVAL) repeat across the range; anything else shows its first occurrence. Attendees are never kept.
    public static func events(_ parsed: [ICSEvent], calendarId: String, in interval: DateInterval,
                              calendar: Calendar = .current, cap: Int = 2_000) -> [CalendarEvent] {
        var out: [CalendarEvent] = []
        for (i, p) in parsed.enumerated() {
            let step = Self.step(p)
            var s = p.start, n = 0
            let dur = p.end.timeIntervalSince(p.start)
            while n < 1_000 {
                let e = s.addingTimeInterval(dur)
                if s >= interval.end { break }
                if e > interval.start {
                    let key = (p.uid ?? "\(i)") + "@\(Int(s.timeIntervalSince1970))"
                    out.append(CalendarEvent(id: "overlay:ics:\(calendarId.suffix(16)):\(fnv(key))", calendarId: calendarId,
                                             subject: p.summary.isEmpty ? "Event" : p.summary, start: s, end: e, isAllDay: p.isAllDay,
                                             location: p.location, bodyPreview: p.notes, showAs: .free, isOrganizer: false))
                    if out.count >= cap { return out }
                }
                guard let step, let next = calendar.date(byAdding: step.0, value: step.1, to: s) else { break }
                s = next; n += 1
            }
        }
        return out
    }

    static func step(_ p: ICSEvent) -> (Calendar.Component, Int)? {
        switch p.repeats {
        case .daily: return (.day, 1)
        case .weekly: return (.day, 7)
        case .monthly: return (.month, 1)
        default: break   // .weekdays (rare in feeds) and .never: first occurrence only, unless a yearly rule
        }
        guard let r = p.rrule?.uppercased() else { return nil }
        let parts = Dictionary(r.split(separator: ";").compactMap { s -> (String, String)? in
            let kv = s.split(separator: "=", maxSplits: 1).map(String.init); return kv.count == 2 ? (kv[0], kv[1]) : nil
        }, uniquingKeysWith: { a, _ in a })
        let plain = parts["COUNT"] == nil && parts["UNTIL"] == nil && (parts["INTERVAL"] ?? "1") == "1" && parts["BYDAY"] == nil
        return parts["FREQ"] == "YEARLY" && plain ? (.year, 1) : nil
    }
}
