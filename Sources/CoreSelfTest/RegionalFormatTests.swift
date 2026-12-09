import Foundation
import MailCore

// Regional formats (BACKLOG §14): .NET → ICU pattern conversion, 12 / 24 h across locales, numbers and sizes in the
// mailbox locale, date-picker locale, and the system fallback when no mailbox settings are known.

@MainActor
func runRegionalFormatTests() {
    section("Regional formats: .NET → ICU, locales, numbers, fallback")
    let utc = TimeZone(identifier: "UTC")!
    let d = ISO8601DateFormatter().date(from: "2026-11-18T14:05:00Z")!

    // Pure pattern conversion.
    check(MailRegionalFormat.icuPattern("h:mm tt") == "h:mm a", ".NET h:mm tt → ICU h:mm a")
    check(MailRegionalFormat.icuPattern("HH:mm") == "HH:mm" && MailRegionalFormat.icuPattern("dd.MM.yyyy") == "dd.MM.yyyy",
          ".NET HH:mm / dd.MM.yyyy unchanged")
    check(MailRegionalFormat.icuPattern("ddd dd/MM/yyyy") == "EEE dd/MM/yyyy", ".NET ddd → ICU EEE")
    check(MailRegionalFormat.icuPattern("yyyy-MM-dd 'at' HH") == "yyyy-MM-dd 'at' HH", "quoted literal kept")
    check(MailRegionalFormat.icuPattern("HH:mm:ss.fff") == "HH:mm:ss.", "fractional seconds dropped")
    check(MailRegionalFormat.icuPattern("t") == nil && MailRegionalFormat.icuPattern(" ") == nil, "standard specifier / blank → nil")

    func fmt(_ date: String, _ time: String, _ loc: String) -> MailRegionalFormat {
        MailRegionalFormat(MailboxRegionalSettings(dateFormat: date, timeFormat: time, locale: loc),
                           fallbackLocale: Locale(identifier: "en_US_POSIX"), timeZone: utc)
    }
    let ch = fmt("dd.MM.yyyy", "HH:mm", "de-CH")
    let us = fmt("M/d/yyyy", "h:mm tt", "en-US")
    let gb = fmt("dd/MM/yyyy", "HH:mm", "en-GB")
    let fr = fmt("dd.MM.yyyy", "HH:mm", "fr-CH")

    // Dates and 12 / 24 h.
    check(ch.shortDate(d) == "18.11.2026" && ch.shortTime(d) == "14:05", "de-CH 18.11.2026 14:05")
    check(us.shortDate(d) == "11/18/2026" && us.shortTime(d).contains("2:05") && us.shortTime(d).contains("PM"),
          "en-US 11/18/2026 2:05 PM (\(us.shortTime(d)))")
    check(gb.shortDate(d) == "18/11/2026" && gb.shortTime(d) == "14:05", "en-GB 18/11/2026 14:05")
    check(fr.shortTime(d) == "14:05" && fr.template(d, "MMMM").lowercased() == "novembre", "fr-CH 14:05, month name in French")
    check(ch.uses24Hour && gb.uses24Hour && fr.uses24Hour && !us.uses24Hour, "24 h: de-CH, en-GB, fr-CH; 12 h: en-US")
    check(ch.hourLabels()[13] == "13:00" && us.hourLabels()[13].hasPrefix("1 ") && us.hourLabels()[13].contains("PM"),
          "calendar hour labels 13:00 / 1 PM")
    check(ch.clock(9 * 60 + 30) == "09:30" && us.clock(21 * 60).hasPrefix("9:00 "), "calendar clock 09:30 / 9:00 PM")
    let usRange = us.eventRange(start: d, end: d.addingTimeInterval(3600), allDay: false)
    check(usRange.contains("PM") && ch.eventRange(start: d, end: d.addingTimeInterval(3600), allDay: false).hasSuffix("14:05 – 15:05"),
          "event range follows the mailbox clock (\(usRange))")
    // A 24-hour pattern on an en-US mailbox wins over the locale's 12-hour default.
    let us24 = fmt("M/d/yyyy", "HH:mm", "en-US")
    check(us24.uses24Hour && us24.shortTime(d) == "14:05", "en-US mailbox with HH:mm → 24 h")

    // Date pickers: mailbox locale + hour cycle.
    check(us.pickerLocale?.hourCycle == .oneToTwelve && us24.pickerLocale?.hourCycle == .zeroToTwentyThree
          && ch.pickerLocale?.hourCycle == .zeroToTwentyThree, "picker locale carries the mailbox 12 / 24 h clock")
    if let l = us24.pickerLocale {
        let f = DateFormatter(); f.locale = l; f.dateStyle = .none; f.timeStyle = .short
        check((f.dateFormat ?? "").contains("HH") && l.language.languageCode?.identifier == "en", "en-US + HH:mm picker formats 24 h (\(f.dateFormat ?? ""))")
    }

    // Weekday names in the mailbox locale, order from the grid's first weekday.
    check(ch.weekdaySymbols(firstWeekday: 2).first?.hasPrefix("Mo") == true && fr.weekdaySymbols(firstWeekday: 2).first?.hasPrefix("lun") == true
          && us.weekdaySymbols(firstWeekday: 1).first == "Sun" && us.weekdaySymbols(firstWeekday: 2).last == "Sun",
          "weekday header names in the mailbox locale, grid order kept")

    // Numbers and sizes.
    check(us.count(1_234_567) == "1,234,567" && gb.count(1_234_567) == "1,234,567", "en-US / en-GB grouping 1,234,567")
    let chN = ch.count(1_234_567), frN = fr.count(1_234_567)
    check(chN != us.count(1_234_567) && !chN.contains(",") && chN.filter(\.isNumber) == "1234567", "de-CH grouping (\(chN))")
    check(!frN.contains(",") && frN.filter(\.isNumber) == "1234567", "fr-CH grouping (\(frN))")
    check(us.byteCount(1_534_000).contains("MB") && fr.byteCount(1_534_000).contains("Mo"), "sizes in the mailbox locale (\(fr.byteCount(1_534_000)))")

    // Fallback: no mailbox settings → exactly the system formats used before.
    let sys = Locale(identifier: "en_GB")
    let none = MailRegionalFormat(nil, fallbackLocale: sys, timeZone: utc)
    let tf = DateFormatter(); tf.locale = sys; tf.timeZone = utc; tf.dateStyle = .none; tf.timeStyle = .short
    let df = DateFormatter(); df.locale = sys; df.timeZone = utc; df.dateStyle = .short; df.timeStyle = .none
    check(!none.hasMailboxLocale && none.pickerLocale == nil, "no settings: no mailbox locale, pickers untouched")
    check(none.shortTime(d) == tf.string(from: d) && none.shortDate(d) == df.string(from: d), "no settings: system short date / time")
    check(none.byteCount(1_534_000) == ByteCountFormatter.string(fromByteCount: 1_534_000, countStyle: .file)
          && none.count(1_234_567) == "1,234,567", "no settings: sizes / counts on the system locale")
    let ui = Locale(identifier: "de")
    check(none.formatLocale(ui: ui) == ui && String(format: "%lld", locale: ch.formatLocale(ui: ui), 1_234_567 as Int64) == chN,
          "string-format counts: mailbox locale when known, else the UI language")
    let partial = MailRegionalFormat(MailboxRegionalSettings(timeZone: "UTC"), fallbackLocale: sys, timeZone: utc)
    check(!partial.hasMailboxLocale && partial.datePattern == nil && partial.pickerLocale == nil, "time zone only (personal / offline) → fallback")

    // Shared instance (non-view helpers) is the one the app sets.
    let saved = MailRegionalFormat.shared
    MailRegionalFormat.shared = us
    check(MailRegionalFormat.shared.hasMailboxLocale && MailRegionalFormat.shared.shortTime(d) == us.shortTime(d), "shared format set once, read anywhere")
    MailRegionalFormat.shared = saved
}
