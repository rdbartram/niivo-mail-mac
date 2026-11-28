import Foundation

// ICS export (RFC 5545) of one or more events, and the gate that decides whether an event may leave the app as a file.
//
// * Lines end in CRLF and are folded at 75 octets without splitting a UTF-8 sequence (continuation lines start with
//   one space, which counts towards the 75).
// * TEXT values escape backslash, semicolon, comma and newlines.
// * Times are UTC (`…Z`) by default. With a zone, DTSTART/DTEND carry `TZID=<IANA id>` and a matching VTIMEZONE is
//   written from the zone's real transitions around the events (explicit observances, no RRULE).
// * All-day events are `VALUE=DATE` with an exclusive DTEND.
// * Attendees and the organiser are never written: an .ics opened elsewhere must not look like an invitation, and the
//   attendee list is the part most often withheld by labels.

public enum ICSExportGate {
    /// nil when the event may be exported; otherwise the reason (fail closed, mirrors `ReaderGates.saveEML`):
    /// private → no; unknown label → no; encrypted → no; the label needs EXPORT **and** EXTRACT (the file carries the
    /// text); the device must allow copying files out of the app.
    public static func reason(_ p: ContentPolicy, deviceCopyOut: Bool) -> String? {
        if p.redactDetails { return "This event is private, so it can't be exported." }
        if case .unknown = p.labelState { return "This event's label isn't in your synced policy, so it can't be exported." }
        if p.bodyIsProtected { return "Encrypted events can't be exported." }
        if !(p.allowExport && p.allowCopy) { return "The sensitivity label doesn't allow exporting this event." }
        if !deviceCopyOut { return "Saving files is blocked by this Mac's trust policy." }
        return nil
    }
}

public enum ICSWriter {
    public static let prodId = "-//niivo//niivo mail//EN"

    /// A whole VCALENDAR. `zone` nil (or UTC) → UTC times; otherwise TZID + VTIMEZONE. `calendar` decides the days of
    /// all-day events (the app's display calendar).
    public static func calendar(_ events: [CalendarEvent], zone: TimeZone? = nil, now: Date = Date(),
                                calendar: Calendar = .current) -> String {
        let z = zone.flatMap { $0.identifier == "UTC" || $0.identifier == "GMT" || $0.identifier == "Etc/UTC" ? nil : $0 }
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:\(prodId)", "CALSCALE:GREGORIAN", "METHOD:PUBLISH"]
        if let z, !events.isEmpty {
            let lo = events.map(\.start).min()!, hi = events.map(\.end).max()!
            lines += vtimezone(z, from: lo, to: hi)
        }
        for e in events { lines += vevent(e, zone: z, now: now, calendar: calendar) }
        lines.append("END:VCALENDAR")
        return lines.map(fold).joined(separator: "\r\n") + "\r\n"
    }

    static func vevent(_ e: CalendarEvent, zone: TimeZone?, now: Date, calendar: Calendar) -> [String] {
        var l = ["BEGIN:VEVENT", "UID:" + escape(e.id), "DTSTAMP:" + utc(now)]
        if e.isAllDay {
            let s = calendar.startOfDay(for: e.start)
            var end = calendar.startOfDay(for: e.end)
            if end <= s { end = calendar.date(byAdding: .day, value: 1, to: s) ?? s.addingTimeInterval(86_400) }
            l.append("DTSTART;VALUE=DATE:" + day(s, calendar))
            l.append("DTEND;VALUE=DATE:" + day(end, calendar))
        } else if let zone {
            l.append("DTSTART;TZID=\(zone.identifier):" + local(e.start, zone))
            l.append("DTEND;TZID=\(zone.identifier):" + local(max(e.end, e.start), zone))
        } else {
            l.append("DTSTART:" + utc(e.start))
            l.append("DTEND:" + utc(max(e.end, e.start)))
        }
        l.append("SUMMARY:" + escape(e.subject))
        if let loc = e.location, !loc.isEmpty { l.append("LOCATION:" + escape(loc)) }
        if let b = e.bodyPreview, !b.isEmpty { l.append("DESCRIPTION:" + escape(b)) }
        if let c = e.categories, !c.isEmpty { l.append("CATEGORIES:" + c.map(escape).joined(separator: ",")) }
        if let u = e.onlineMeetingURL { l.append("URL:" + u.absoluteString) }
        if e.legacySensitivity == .private { l.append("CLASS:PRIVATE") }
        l.append("TRANSP:" + (e.showAs == .free ? "TRANSPARENT" : "OPAQUE"))
        if e.isCancelled { l.append("STATUS:CANCELLED") }
        else if e.showAs == .tentative { l.append("STATUS:TENTATIVE") }
        l.append("END:VEVENT")
        return l
    }

    /// VTIMEZONE from the zone's transitions in [from − 1 year, to + 1 year]: one opening observance plus one per
    /// transition (each with TZOFFSETFROM / TZOFFSETTO and a local DTSTART in the "from" offset).
    static func vtimezone(_ z: TimeZone, from: Date, to: Date) -> [String] {
        let start = from.addingTimeInterval(-366 * 86_400), end = to.addingTimeInterval(366 * 86_400)
        var l = ["BEGIN:VTIMEZONE", "TZID:\(z.identifier)"]
        func obs(_ at: Date, fromOff: Int, toOff: Int, dst: Bool) {
            l.append(dst ? "BEGIN:DAYLIGHT" : "BEGIN:STANDARD")
            l.append("DTSTART:" + localWall(at, offset: fromOff))
            l.append("TZOFFSETFROM:" + offset(fromOff))
            l.append("TZOFFSETTO:" + offset(toOff))
            if let n = z.abbreviation(for: at.addingTimeInterval(1)) { l.append("TZNAME:" + escape(n)) }
            l.append(dst ? "END:DAYLIGHT" : "END:STANDARD")
        }
        let o0 = z.secondsFromGMT(for: start)
        obs(start, fromOff: o0, toOff: o0, dst: z.isDaylightSavingTime(for: start))
        var t = start
        var guardCount = 0
        while let n = z.nextDaylightSavingTimeTransition(after: t), n < end, guardCount < 16 {
            obs(n, fromOff: z.secondsFromGMT(for: n.addingTimeInterval(-1)), toOff: z.secondsFromGMT(for: n),
                dst: z.isDaylightSavingTime(for: n))
            t = n; guardCount += 1
        }
        l.append("END:VTIMEZONE")
        return l
    }

    // MARK: Values

    /// RFC 5545 TEXT escaping.
    public static func escape(_ s: String) -> String {
        var out = ""
        for c in s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") {
            switch c {
            case "\\": out += "\\\\"
            case ";": out += "\\;"
            case ",": out += "\\,"
            case "\n": out += "\\n"
            default:
                // Control characters other than tab aren't allowed in TEXT.
                if c.unicodeScalars.allSatisfy({ $0.value >= 0x20 || $0 == "\t" }) && c != "\u{7F}" { out.append(c) }
            }
        }
        return out
    }

    /// Folds one content line at 75 octets. Never splits a character (so never a UTF-8 sequence).
    public static func fold(_ line: String) -> String {
        guard line.utf8.count > 75 else { return line }
        var parts: [String] = [], cur = "", used = 0, limit = 75
        for c in line {
            let n = String(c).utf8.count
            if used + n > limit {
                parts.append(cur); cur = ""; used = 0; limit = 74   // continuation: the leading space is one octet
            }
            cur.append(c); used += n
        }
        parts.append(cur)
        return parts.enumerated().map { $0.offset == 0 ? $0.element : " " + $0.element }.joined(separator: "\r\n")
    }

    static func utc(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: d)
    }
    static func local(_ d: Date, _ z: TimeZone) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = z
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.string(from: d)
    }
    static func localWall(_ d: Date, offset: Int) -> String {
        local(d, TimeZone(secondsFromGMT: offset) ?? TimeZone(identifier: "UTC")!)
    }
    static func day(_ d: Date, _ c: Calendar) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = c.timeZone; f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyyMMdd"
        return f.string(from: d)
    }
    static func offset(_ s: Int) -> String {
        let a = abs(s)
        return String(format: "%@%02d%02d", s < 0 ? "-" : "+", a / 3600, (a % 3600) / 60)
    }

    /// A file name for the export: the subject made safe, or "Event".
    public static func fileName(for e: CalendarEvent) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        var n = e.subject.components(separatedBy: bad).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        while n.hasPrefix(".") { n.removeFirst() }
        if n.isEmpty { n = "Event" }
        return String(n.prefix(80)) + ".ics"
    }
}
