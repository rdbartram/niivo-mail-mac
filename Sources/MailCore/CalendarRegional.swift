import Foundation
import CalendarCore

// Calendar surfaces through the mailbox's regional formats (MailRegionalFormat), and working-hours shading.

public extension MailRegionalFormat {
    /// 24-hour clock unless the mailbox's time pattern (or, without one, the locale) uses a 12-hour clock.
    var uses24Hour: Bool {
        if let t = timePattern { return !t.contains("h") && !t.contains("a") }
        let f = DateFormatter(); f.locale = locale; f.dateStyle = .none; f.timeStyle = .short
        return !(f.dateFormat ?? "").contains("a")
    }

    /// Hour labels for the time grid, 0…23 (precompute once: each formatter is built per call).
    /// 24 h → "09:00"; 12 h → "9 AM" style from the locale's AM/PM symbols.
    func hourLabels() -> [String] {
        if uses24Hour { return (0..<24).map { String(format: "%02d:00", $0) } }
        let f = DateFormatter(); f.locale = locale
        let am = f.amSymbol ?? "AM", pm = f.pmSymbol ?? "PM"
        return (0..<24).map { h in "\(h % 12 == 0 ? 12 : h % 12) \(h < 12 ? am : pm)" }
    }

    /// Minutes from midnight as a wall-clock time ("09:30" / "9:30 AM"); 1440 → "24:00" / "12:00 AM".
    func clock(_ minutes: Int) -> String {
        let m = max(0, minutes), h = (m / 60), mm = m % 60
        if uses24Hour { return String(format: "%02d:%02d", h, mm) }
        let f = DateFormatter(); f.locale = locale
        let suffix = (h % 24) < 12 ? (f.amSymbol ?? "AM") : (f.pmSymbol ?? "PM")
        let h12 = (h % 12 == 0) ? 12 : h % 12
        return String(format: "%d:%02d ", h12, mm) + suffix
    }

    /// A localised template ("MMMMyyyy", "EEEEd", "EEE", "d") in the mailbox locale and zone.
    func template(_ d: Date, _ t: String) -> String {
        let f = DateFormatter(); f.locale = locale; f.timeZone = timeZone; f.setLocalizedDateFormatFromTemplate(t)
        return f.string(from: d)
    }

    /// "Mon 18.11.2026" style: weekday + the mailbox short date.
    func dayTitle(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = locale; f.timeZone = timeZone; f.setLocalizedDateFormatFromTemplate("EEEE")
        return f.string(from: d) + " " + shortDate(d)
    }

    /// Event time range for the inspector / agenda / print: all day, same day, or across days.
    func eventRange(start: Date, end: Date, allDay: Bool) -> String {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = timeZone
        if allDay {
            let last = cal.date(byAdding: .day, value: -1, to: end) ?? start
            return cal.isDate(start, inSameDayAs: last) || last < start ? dayTitle(start) + " · all day"
                : dayTitle(start) + " – " + dayTitle(last) + " · all day"
        }
        if cal.isDate(start, inSameDayAs: end) { return dayTitle(start) + " " + shortTime(start) + " – " + shortTime(end) }
        return dayTitle(start) + " " + shortTime(start) + " – " + dayTitle(end) + " " + shortTime(end)
    }
}

// MARK: - Working hours

public enum WorkingHoursShade {
    /// "08:30:00", "08:30:00.0000000", "8:30" → minutes from midnight.
    public static func minutes(_ s: String) -> Int? {
        let parts = s.split(separator: ":")
        guard parts.count >= 2, let h = Int(parts[0]), let m = Int(parts[1].prefix(2)), (0...24).contains(h), (0..<60).contains(m) else { return nil }
        return h * 60 + m
    }

    static let dayNames = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

    /// Non-working minute ranges (display-local minutes from midnight) for one day of the grid. `day` is any instant in
    /// that display day; `display` is the grid's calendar. The working window is in the mailbox's working-hours zone
    /// (IANA or Windows name); it is converted per day, so DST and other zones land in the right place. nil hours or an
    /// unusable value → no shading at all (never guess).
    public static func offRanges(_ wh: WorkingHours?, day: Date, display: Calendar) -> [Range<Int>]? {
        guard let wh, let s = minutes(wh.startTime), let e = minutes(wh.endTime), s < e else { return nil }
        let days = Set(wh.daysOfWeek.map { $0.lowercased() })
        guard !days.isEmpty else { return nil }
        let zone = WindowsTimeZones.resolve(wh.timeZone) ?? display.timeZone
        var whCal = Calendar(identifier: .gregorian); whCal.timeZone = zone
        let d0 = display.startOfDay(for: day)
        guard let d1 = display.date(byAdding: .day, value: 1, to: d0) else { return nil }
        let dayLen = Int(d1.timeIntervalSince(d0) / 60)
        // Working windows that may touch this display day: the working-zone days around it.
        var work: [Range<Int>] = []
        for k in -1...1 {
            guard let wd = whCal.date(byAdding: .day, value: k, to: whCal.startOfDay(for: d0)) else { continue }
            guard days.contains(dayNames[whCal.component(.weekday, from: wd) - 1]) else { continue }
            let ws = wd.addingTimeInterval(TimeInterval(s * 60)), we = wd.addingTimeInterval(TimeInterval(e * 60))
            let a = max(0, Int(ws.timeIntervalSince(d0) / 60)), b = min(dayLen, Int(we.timeIntervalSince(d0) / 60))
            if a < b { work.append(a..<b) }
        }
        work.sort { $0.lowerBound < $1.lowerBound }
        var off: [Range<Int>] = [], cursor = 0
        for w in work {
            if w.lowerBound > cursor { off.append(cursor..<w.lowerBound) }
            cursor = max(cursor, w.upperBound)
        }
        if cursor < dayLen { off.append(cursor..<dayLen) }
        return off
    }
}
