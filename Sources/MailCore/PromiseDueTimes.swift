import Foundation

// PLATFORM02-HOOK: promise due TIMES and WORKING-DAY due dates (DE/EN/FR/IT), on top of PromiseDates (Promises.swift).
// * Times of day: "by 3pm", "before 15:30", "by noon", "bis 15 Uhr", "vor 15.30 Uhr", "bis Mittag", "avant 15h",
//   "d'ici 15h30", "avant midi", "entro le 15", "entro le ore 15:30", "prima delle 15", "entro mezzogiorno".
//   A bare number ("by 3", "entro 15 giorni") is never a time.
// * Working days: "in 3 working/business days", "next business day", "innerhalb von 3 Arbeitstagen", "nächster
//   Werktag", "dans 3 jours ouvrables", "prochain jour ouvrable", "entro 3 giorni lavorativi", "prossimo giorno
//   lavorativo". Weekends are skipped; holidays come from an optional `PromiseHolidayCalendar`.
// * `due` stays the START of the due day (overdue / due-today / sorting depend on it); the time goes to `dueAt`.
// All maths through the caller's `Calendar`.

/// Optional holiday source for working-day due dates (none by default: only weekends are skipped).
public protocol PromiseHolidayCalendar: Sendable {
    func isHoliday(_ day: Date, calendar: Calendar) -> Bool
}

public struct NoPromiseHolidays: PromiseHolidayCalendar {
    public init() {}
    public func isHoliday(_ day: Date, calendar: Calendar) -> Bool { false }
}

/// Fixed list of (year, month, day) holidays (tests, or a configured regional list).
public struct FixedPromiseHolidays: PromiseHolidayCalendar {
    public var days: Set<DateComponents>
    public init(_ ymd: [(Int, Int, Int)]) { days = Set(ymd.map { DateComponents(year: $0.0, month: $0.1, day: $0.2) }) }
    public func isHoliday(_ day: Date, calendar: Calendar) -> Bool {
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        return days.contains(DateComponents(year: c.year, month: c.month, day: c.day))
    }
}

public struct PromiseDue: Sendable, Hashable {
    /// Start of the due day.
    public var day: Date
    /// The stated time on that day, when one was stated.
    public var at: Date?
    public init(day: Date, at: Date?) { self.day = day; self.at = at }
}

public enum PromiseDueTimes {
    static let rx = PromiseRegex.shared

    // MARK: Working days

    public static func isWorkingDay(_ d: Date, calendar: Calendar, holidays: PromiseHolidayCalendar = NoPromiseHolidays()) -> Bool {
        !calendar.isDateInWeekend(d) && !holidays.isHoliday(d, calendar: calendar)
    }

    /// The start of the n-th working day after `from`'s day (n ≥ 1).
    public static func addWorkingDays(_ n: Int, to from: Date, calendar: Calendar,
                                      holidays: PromiseHolidayCalendar = NoPromiseHolidays()) -> Date? {
        var d = calendar.startOfDay(for: from), left = max(1, n), guardSteps = 0
        while left > 0 {
            guard let next = calendar.date(byAdding: .day, value: 1, to: d) else { return nil }
            d = calendar.startOfDay(for: next); guardSteps += 1
            if guardSteps > 400 { return nil }
            if isWorkingDay(d, calendar: calendar, holidays: holidays) { left -= 1 }
        }
        return d
    }

    static var numberAlt: String { PromiseDates.numberWords.keys.sorted { $0.count > $1.count }.joined(separator: "|") }
    static func number(_ g: String?) -> Int? {
        let w = (g ?? "").lowercased()
        return Int(w) ?? PromiseDates.numberWords[w]
    }

    /// (range, working-day count) hits.
    static func workingDayHits(_ s: String) -> [(NSRange, Int)] {
        let n = "(\\d{1,2}|\(numberAlt))"
        let counted = [
            "\\b(?:in|within)\\s+\(n)\\s+(?:working|business)\\s+days?\\b",
            "\\b(?:in|innerhalb(?:\\s+von)?|binnen)\\s+\(n)\\s+(?:arbeitstag|werktag)(?:en|e)?\\b",
            "\\b(?:dans|sous|d'ici)\\s+\(n)\\s+jours?\\s+(?:ouvrables?|ouvrés?|ouvres?)\\b",
            "\\b(?:in|entro|tra|fra)\\s+\(n)\\s+giorni\\s+lavorativi\\b",
        ]
        let next = [
            "\\bnext\\s+(?:working|business)\\s+day\\b",
            "\\bnächste[nr]?\\s+(?:arbeitstag|werktag)\\b",
            "\\bprochain\\s+jour\\s+ouvr(?:able|é|e)\\b",
            "\\bprossimo\\s+giorno\\s+lavorativo\\b",
        ]
        var out: [(NSRange, Int)] = []
        for p in counted { for m in rx.matches(p, s) { if let k = number(m.groups[1]), (1...60).contains(k) { out.append((m.range, k)) } } }
        for p in next { for m in rx.matches(p, s) { out.append((m.range, 1)) } }
        return out
    }

    // MARK: Times of day

    struct TimeHit { var range: NSRange; var hour: Int; var minute: Int }

    static func timeHits(_ s: String) -> [TimeHit] {
        var out: [TimeHit] = []
        func add(_ r: NSRange, _ h: Int?, _ m: Int?) {
            guard let h, (0...23).contains(h), (0...59).contains(m ?? 0) else { return }
            out.append(TimeHit(range: r, hour: h, minute: m ?? 0))
        }
        func int(_ g: String?) -> Int? { g.flatMap { Int($0) } }
        // EN 12-hour: "by 3pm", "before 3:30 p.m."
        for m in rx.matches("\\b(?:by|before|until|till|at|no later than)\\s+(\\d{1,2})(?::(\\d{2}))?\\s*(am|pm|a\\.m\\.|p\\.m\\.)(?![a-z])", s) {
            guard let h = int(m.groups[1]), (1...12).contains(h) else { continue }
            let pm = (m.groups[3] ?? "").lowercased().hasPrefix("p")
            add(m.range, pm ? (h % 12) + 12 : h % 12, int(m.groups[2]))
        }
        // 24-hour with minutes after a deadline word (EN / DE / FR / IT).
        for m in rx.matches("\\b(?:by|before|until|no later than|bis|vor|spätestens|avant|d'ici|pour|jusqu'à)\\s+(?:spätestens\\s+|um\\s+)?(\\d{1,2}):(\\d{2})\\b(?!\\s*(?:am|pm))", s) {
            add(m.range, int(m.groups[1]), int(m.groups[2]))
        }
        // DE "bis 15 Uhr", "vor 15.30 Uhr", "bis spätestens um 9 Uhr"
        for m in rx.matches("\\b(?:bis|vor|um|spätestens)\\s+(?:spätestens\\s+)?(?:um\\s+)?(\\d{1,2})(?:[:.](\\d{2}))?\\s*uhr\\b", s) {
            add(m.range, int(m.groups[1]), int(m.groups[2]))
        }
        // FR "avant 15h", "d'ici 15h30", "pour 9 h 15"
        for m in rx.matches("\\b(?:avant|d'ici|pour|à|jusqu'à)\\s+(\\d{1,2})\\s*h(?:\\s*(\\d{2}))?(?![a-zé])", s) {
            add(m.range, int(m.groups[1]), int(m.groups[2]))
        }
        // IT "entro le 15", "entro le ore 15:30", "prima delle 15", "alle 15" — never "entro 15 giorni"
        for m in rx.matches("\\b(?:entro\\s+le|prima\\s+delle|alle|per\\s+le|entro\\s+le\\s+ore|entro\\s+ore)\\s+(?:ore\\s+)?(\\d{1,2})(?:[:.](\\d{2}))?\\b(?!\\s*(?:giorni|settimane|mesi|\\.\\d))", s) {
            add(m.range, int(m.groups[1]), int(m.groups[2]))
        }
        // Noon
        for m in rx.matches("\\b(?:by|before|at)\\s+(?:noon|midday)\\b|\\b(?:bis|vor)\\s+(?:zum\\s+)?mittag\\b|\\bavant\\s+midi\\b|\\b(?:entro|prima di)\\s+mezzogiorno\\b", s) {
            add(m.range, 12, 0)
        }
        return out
    }

    // MARK: Resolve

    /// The earliest stated due day (calendar or working days) plus the stated time, when any. A time alone means the
    /// sent day, or the next day when that time had already passed at sending.
    public static func resolve(_ s: String, sentAt: Date, calendar: Calendar = .current,
                               holidays: PromiseHolidayCalendar = NoPromiseHolidays()) -> PromiseDue? {
        var masked = s
        func mask(_ r: NSRange) {
            let m = masked as NSString
            guard r.location + r.length <= m.length else { return }
            masked = m.replacingCharacters(in: r, with: String(repeating: " ", count: r.length))
        }
        // Working-day phrases first: "dans 3 jours ouvrables" must not also count as "dans 3 jours".
        let wd = workingDayHits(s)
        var days: [Date] = wd.compactMap { addWorkingDays($0.1, to: sentAt, calendar: calendar, holidays: holidays) }
        wd.forEach { mask($0.0) }
        let times = timeHits(s).sorted { $0.range.location < $1.range.location }
        times.forEach { mask($0.range) }
        if let d = PromiseDates.resolve(masked, sentAt: sentAt, calendar: calendar) { days.append(d) }
        let day = days.min()
        guard let t = times.first else { return day.map { PromiseDue(day: $0, at: nil) } }
        let base = day ?? calendar.startOfDay(for: sentAt)
        guard var at = calendar.date(bySettingHour: t.hour, minute: t.minute, second: 0, of: base) else {
            return day.map { PromiseDue(day: $0, at: nil) }
        }
        if day == nil, at <= sentAt {   // "by 3pm" sent at 4pm → tomorrow 3pm
            guard let next = calendar.date(byAdding: .day, value: 1, to: base),
                  let a = calendar.date(bySettingHour: t.hour, minute: t.minute, second: 0, of: next) else { return nil }
            at = a
        }
        return PromiseDue(day: calendar.startOfDay(for: at), at: at)
    }
}
