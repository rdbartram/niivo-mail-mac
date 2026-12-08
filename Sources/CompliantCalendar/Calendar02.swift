import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CalendarCore
import MailCore

// CAL02 (docs/BACKLOG.md §8): export an event as .ics, holiday / subscribed overlay calendars, print the visible
// range, "Brief me". Decisions live in CalendarCore / MailCore (tested in Calendar02Tests); this file is the wiring.
// Hooks into existing files are marked CAL02-HOOK.

// MARK: - Export .ics

@MainActor enum CalendarExport {
    /// The inspector's policy (Purview-adjusted) decides; the device's copy-out rule too. Panel on main, write off main.
    static func exportICS(_ e: CalendarEvent, app: AppModel) {
        let p = PurviewEventPolicy.adjusted(app.policy(for: e), eventId: e.id)
        if let why = ICSExportGate.reason(p, deviceCopyOut: app.trust.effectivePolicy(forAccount: app.focusedAccountId).allowCopyOut) {
            CalendarNotice.show(L("The event can't be exported"), why); return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ics") ?? .data]
        panel.nameFieldStringValue = ICSWriter.fileName(for: e)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let text = ICSWriter.calendar([e], zone: nil, now: Date(), calendar: .current)
        Task.detached(priority: .userInitiated) {
            do { try Data(text.utf8).write(to: dest, options: .atomic) }
            catch { await MainActor.run { CalendarNotice.show(L("The event couldn't be saved"), L("Check the folder and try again.")) } }
        }
    }
}

@MainActor enum CalendarNotice {
    static func show(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.alertStyle = .warning
        a.addButton(withTitle: L("OK"))
        if let w = NSApp.keyWindow { a.beginSheetModal(for: w) } else { a.runModal() }
    }
}

// MARK: - Overlay calendars (holidays, subscribed feeds)

/// Read-only, never stored as events. Region choice in UserDefaults (not sensitive); subscription URLs sealed in the
/// calendar store (they often carry a secret token) and never logged. Feeds are fetched over https only, off main.
@MainActor @Observable final class OverlayCalendarsModel {
    static let shared = OverlayCalendarsModel()
    static let regionsKey = "calendar.holidayRegions"
    nonisolated static let subscriptionsKey = "overlaySubscriptions"

    var regions: [HolidayRegion] = (UserDefaults.standard.stringArray(forKey: OverlayCalendarsModel.regionsKey) ?? [])
        .compactMap(HolidayRegion.init(rawValue:)) {
        didSet { UserDefaults.standard.set(regions.map(\.rawValue), forKey: Self.regionsKey) }
    }
    private(set) var subscriptions: [String] = []
    private(set) var feeds: [String: [ICSEvent]] = [:]
    var feedErrors: [String: String] = [:]
    var showSubscribe = false
    var subscribeDraft = ""
    var subscribeError: String?
    var subscribing = false
    @ObservationIgnored private var loaded = false
    /// Bumped by `clear()`: results of work started before a lock / sign-out / wipe are dropped.
    @ObservationIgnored private var gen = 0
    /// Sealed writes run off main, one after another (a later list never lands before an earlier one).
    @ObservationIgnored private var writeChain: Task<Void, Never>?

    // Birthdays (Outlook contacts' `birthday`, memory only).
    static let birthdaysKey = "calendar.birthdays"
    var birthdaysOn: Bool = UserDefaults.standard.bool(forKey: OverlayCalendarsModel.birthdaysKey) {
        didSet { UserDefaults.standard.set(birthdaysOn, forKey: Self.birthdaysKey) }
    }
    private(set) var birthdayContacts: [Contact] = []
    @ObservationIgnored private var birthdaysLoading = false

    func isOn(_ r: HolidayRegion) -> Bool { regions.contains(r) }
    func toggle(_ r: HolidayRegion, _ app: AppModel) {
        if let i = regions.firstIndex(of: r) { regions.remove(at: i) } else { regions.append(r) }
        app.reload()
    }

    /// CAL02-HOOK (AppModel.reload): overlay events for what's on screen. In memory, cheap (no store, no network).
    func events(in interval: DateInterval) -> [CalendarEvent] {
        var out = HolidayCalendars.events(regions: regions, in: interval)
        for (u, parsed) in feeds {
            guard let url = URL(string: u) else { continue }
            out += ICSSubscription.events(parsed, calendarId: ICSSubscription.calendarId(for: url), in: interval)
        }
        if birthdaysOn { out += BirthdayCalendar.events(birthdayContacts.isEmpty ? PeopleHub.shared.contacts : birthdayContacts, in: interval) }
        return out
    }

    /// CAL02-HOOK (AppModel lock / sign-out / wipe): subscriptions, feeds and birthdays leave memory with the session.
    /// Region / birthday toggles are view preferences (UserDefaults) and stay.
    func clear() {
        gen += 1
        loaded = false; subscriptions = []; feeds = [:]; feedErrors = [:]; birthdayContacts = []; birthdaysLoading = false
        showSubscribe = false; subscribeDraft = ""; subscribeError = nil; subscribing = false
    }

    /// Sealed read off main; results published on main.
    func load(_ app: AppModel) {
        if birthdaysOn { loadBirthdays(app) }
        guard !loaded, let store = app.extrasStore else { return }
        loaded = true
        let g = gen
        Task {
            let subs = await Task.detached(priority: .utility) { store.sealed([String].self, for: OverlayCalendarsModel.subscriptionsKey) ?? [] }.value
            guard g == gen else { return }
            subscriptions = subs
            for s in subs { fetch(s, app) }
        }
    }

    private func persist(_ store: LocalStore) {
        let list = subscriptions, prev = writeChain
        writeChain = Task.detached(priority: .utility) {
            await prev?.value
            try? store.setSealed(list, for: OverlayCalendarsModel.subscriptionsKey)
        }
    }

    func subscribe(_ app: AppModel) {
        guard let url = ICSSubscription.normalisedURL(subscribeDraft) else {
            subscribeError = L("Enter an https:// or webcal:// calendar address."); return
        }
        guard let store = app.extrasStore else { subscribeError = L("The calendar store isn't open."); return }
        let key = url.absoluteString
        if subscriptions.contains(key) { subscribeError = L("That calendar is already subscribed."); return }
        subscribing = true; subscribeError = nil
        let g = gen
        Task {
            let parsed = await Self.download(url)
            guard g == gen else { return }
            subscribing = false
            guard let parsed else { subscribeError = L("That address didn't return a calendar file."); return }
            subscriptions.append(key)
            persist(store)
            feeds[key] = parsed
            showSubscribe = false; subscribeDraft = ""
            app.reload()
        }
    }

    func unsubscribe(_ key: String, _ app: AppModel) {
        subscriptions.removeAll { $0 == key }; feeds[key] = nil; feedErrors[key] = nil
        if let store = app.extrasStore { persist(store) }
        app.reload()
    }

    private func fetch(_ key: String, _ app: AppModel) {
        guard let url = ICSSubscription.normalisedURL(key) else { return }
        let g = gen
        Task {
            let parsed = await Self.download(url)
            guard g == gen, subscriptions.contains(key) else { return }
            if let parsed { feeds[key] = parsed; feedErrors[key] = nil; app.reload() }
            else { feedErrors[key] = L("Couldn't refresh") }
        }
    }

    func setBirthdays(_ on: Bool, _ app: AppModel) {
        birthdaysOn = on
        if on { loadBirthdays(app) }
        app.reload()
    }

    /// The contacts People already fetched (they carry `birthday`), else one silent fetch of the default folder.
    /// No Contacts consent → no contacts → the overlay stays empty.
    private func loadBirthdays(_ app: AppModel) {
        let hub = PeopleHub.shared
        if !hub.contacts.isEmpty { birthdayContacts = hub.contacts.filter { $0.birthday != nil }; app.reload(); return }
        guard !birthdaysLoading, birthdayContacts.isEmpty, let svc = hub.service else { return }
        birthdaysLoading = true
        let g = gen
        Task {
            let cs = (try? await svc.contacts(folderId: nil, owner: nil)) ?? []
            guard g == gen else { return }
            birthdaysLoading = false
            birthdayContacts = cs.filter { $0.birthday != nil }
            app.reload()
        }
    }

    /// https only, 2 MB cap, no cookies / cache, parse off main.
    nonisolated static func download(_ url: URL) async -> [ICSEvent]? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false; cfg.requestCachePolicy = .reloadIgnoringLocalCacheData; cfg.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        guard url.scheme == "https", let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200, resp.url?.scheme == "https", data.count < 2_000_000 else { return nil }
        return await Task.detached(priority: .utility) { () -> [ICSEvent]? in
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                  text.contains("BEGIN:VCALENDAR") else { return nil }
            return ICSParser.parse(text)
        }.value
    }

    /// Display name of a feed (host only: the path / query may hold a token).
    static func displayName(_ key: String) -> String { URL(string: key)?.host ?? L("Subscribed calendar") }
}

struct SubscribeCalendarSheet: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let o = OverlayCalendarsModel.shared
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Subscribe to a Calendar")).font(.headline)
            Text(L("A read-only calendar from an https:// or webcal:// address. It's shown beside your calendars and isn't added to Exchange."))
                .font(.callout).foregroundStyle(.secondary)
            TextField("https://…/calendar.ics", text: Bindable(o).subscribeDraft).textFieldStyle(.roundedBorder).frame(minWidth: 380)
            if let e = o.subscribeError { Text(e).font(.caption).foregroundStyle(.red) }
            if !o.subscriptions.isEmpty {
                Divider()
                ForEach(o.subscriptions, id: \.self) { s in
                    HStack {
                        NSymbol("calendar.badge.clock")
                        Text(OverlayCalendarsModel.displayName(s))
                        if let err = o.feedErrors[s] { Text(err).font(.caption).foregroundStyle(.orange) }
                        Spacer()
                        Button(L("Remove")) { o.unsubscribe(s, model) }
                    }.font(.callout)
                }
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { o.showSubscribe = false }.keyboardShortcut(.cancelAction)
                Button(o.subscribing ? L("Subscribing…") : L("Subscribe")) { o.subscribe(model) }
                    .keyboardShortcut(.defaultAction).disabled(o.subscribing || o.subscribeDraft.isEmpty)
            }
        }
        .padding(20)
    }
}

/// CAL02-HOOK (CalendarExtrasCommands): holiday toggles, subscribe, print.
struct Calendar02Commands: View {
    var model: AppModel
    var body: some View {
        let o = OverlayCalendarsModel.shared
        Menu(L("Holiday Calendars")) {
            ForEach(HolidayRegion.allCases) { r in
                Toggle(L(r.title), isOn: Binding(get: { o.isOn(r) }, set: { _ in o.toggle(r, model) }))
            }
        }
        Toggle(L("Birthdays (Contacts)"), isOn: Binding(get: { o.birthdaysOn }, set: { o.setBirthdays($0, model) }))
        Button(L("Subscribe to Calendar…")) { model.section = .calendar; o.load(model); o.subscribeError = nil; o.showSubscribe = true }
        Button(L("Print Calendar…")) { model.section = .calendar; CalendarPrinter.print(model) }
    }
}

// MARK: - Print

@MainActor enum CalendarPrinter {
    static func print(_ app: AppModel) {
        if let why = CalendarPrint.refusal(devicePrint: app.trust.effectivePolicy(forAccount: app.focusedAccountId).allowPrint) {
            CalendarNotice.show(L("The calendar can't be printed"), why); return
        }
        let range = app.visibleRange
        let fmt = A11yPrefs.shared.regional
        let title: String = {
            let last = Calendar.current.date(byAdding: .day, value: -1, to: range.end) ?? range.start
            return app.viewMode.title + " · " + fmt.shortDate(range.start) + " – " + fmt.shortDate(last)
        }()
        let doc = CalendarPrint.build(title: title, events: app.weekEvents, interval: range,
                                      policy: { PurviewEventPolicy.adjusted(app.policy(for: $0), eventId: $0.id) }, format: fmt)
        let host = NSHostingView(rootView: CalendarPrintView(doc: doc).environment(\.colorScheme, .light))
        let width: CGFloat = 540
        host.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        let h = max(host.fittingSize.height, 100)
        host.frame = NSRect(x: 0, y: 0, width: width, height: h)
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        info.horizontalPagination = .fit; info.verticalPagination = .automatic
        info.isHorizontallyCentered = false; info.isVerticallyCentered = false
        let op = NSPrintOperation(view: host, printInfo: info)
        op.jobTitle = title
        op.showsPrintPanel = true; op.showsProgressPanel = true
        if let w = NSApp.keyWindow ?? NSApp.mainWindow { op.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil) }
        else { op.run() }
    }
}

/// Print-only layout: plain black on white, one block per day, markings of what's printed with details.
struct CalendarPrintView: View {
    var doc: CalendarPrintDoc
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(doc.headerMarkings, id: \.self) { Text($0).font(.system(size: 10, weight: .semibold)).frame(maxWidth: .infinity) }
            Text(doc.title).font(.system(size: 16, weight: .semibold))
            if doc.days.isEmpty { Text(L("Nothing scheduled.")).font(.system(size: 11)) }
            ForEach(Array(doc.days.enumerated()), id: \.offset) { _, d in
                VStack(alignment: .leading, spacing: 3) {
                    Text(d.title).font(.system(size: 12, weight: .semibold))
                    Rectangle().fill(.black.opacity(0.3)).frame(height: 0.5)
                    ForEach(Array(d.items.enumerated()), id: \.offset) { _, i in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(i.time).font(.system(size: 10).monospacedDigit()).frame(width: 110, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(i.title + (i.label.map { "  [\($0)]" } ?? "")).font(.system(size: 11, weight: i.kind == .full ? .medium : .regular))
                                if let det = i.detail { Text(det).font(.system(size: 10)).foregroundStyle(.black.opacity(0.7)) }
                            }
                        }
                    }
                }
            }
            if doc.withheld > 0 {
                Text(L("%lld items shown as time only: their label or privacy setting doesn't allow printing details.", doc.withheld))
                    .font(.system(size: 9)).foregroundStyle(.black.opacity(0.6))
            }
            ForEach(doc.footerMarkings, id: \.self) { Text($0).font(.system(size: 9)).frame(maxWidth: .infinity) }
        }
        .foregroundStyle(.black)
        .padding(24)
        .frame(width: 540, alignment: .topLeading)
        .background(.white)
    }
}

// MARK: - Inspector extras (export, Brief me, overlay tag)

/// CAL02-HOOK (EventInspector): one row under the action buttons.
struct EventInspectorExtras: View {
    @Environment(AppModel.self) private var model
    var event: CalendarEvent
    var policy: ContentPolicy

    var body: some View {
        let exportWhy = ICSExportGate.reason(policy, deviceCopyOut: model.trust.effectivePolicy(forAccount: model.focusedAccountId).allowCopyOut)
        let b = MeetingBriefModel.shared
        let briefWhy = b.unavailable(event, policy: policy, app: model)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if OverlayCalendar.isOverlay(event) { Tag(L("Read-only calendar")) }
                Button { CalendarExport.exportICS(event, app: model) } label: { NLabel(L("Export .ics…"), systemImage: "square.and.arrow.up") }
                    .modifier(BrandButton()).disabled(exportWhy != nil).help(exportWhy ?? L("Save this event as a calendar file"))
                if !OverlayCalendar.isOverlay(event) {
                    Button { b.run(event, policy: policy, app: model) } label: {
                        NLabel(b.busy && b.eventId == event.id ? L("Briefing…") : L("Brief me"), systemImage: "sparkles")
                    }
                    .modifier(BrandButton()).disabled(briefWhy != nil || b.busy).help(briefWhy ?? L("A short brief from the attendees' recent mail and open promises"))
                }
                Spacer()
            }
            .controlSize(.small)
            if b.eventId == event.id { MeetingBriefView(model: b) }
        }
        .padding(.horizontal, 18).padding(.top, 8)
    }
}

// MARK: - Brief me

@MainActor @Observable final class MeetingBriefModel {
    static let shared = MeetingBriefModel()
    private(set) var eventId: String?
    private(set) var busy = false
    private(set) var brief: MeetingBrief?
    private(set) var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// nil when the button may run; otherwise why not.
    func unavailable(_ e: CalendarEvent, policy: ContentPolicy, app: AppModel) -> String? {
        guard let a = app.mail.ai.assistant else { return L("Set up AI and open mail first") }
        guard let p = a.route(.meetingBrief) else { return L("AI isn't available for this under your organisation's policy") }
        switch a.gate.eventExposure(policy, tier: p.tier) {
        case .excluded: return L("This event can't be shared with AI")
        case .metadata: return L("This event's label lets AI see only its time")
        case .content: return nil
        }
    }

    func close() { task?.cancel(); task = nil; eventId = nil; brief = nil; error = nil; busy = false }

    func run(_ e: CalendarEvent, policy: ContentPolicy, app: AppModel) {
        guard let a = app.mail.ai.assistant, let tier = a.route(.meetingBrief)?.tier else { return }
        task?.cancel()
        eventId = e.id; brief = nil; error = nil; busy = true
        let mail = app.mail
        let store = mail.store
        let me = Set(([mail.me?.address] + mail.settings.identities.map(\.address)).compactMap { $0?.lowercased() })
        let label = policy.label?.name
        let gate = a.gate
        let ledger = store?.promises
        let id = e.id
        let engine = mail.compliance
        task = Task { [weak self] in
            // Store scans off main: bounded per attendee (Sent scan 500 rows, 8 attendees at most).
            let (candidates, promises) = await Task.detached(priority: .userInitiated) { () -> ([(message: MailMessage, mailbox: String)], [MeetingBriefPromise]) in
                guard let store else { return ([], []) }
                var out: [(message: MailMessage, mailbox: String)] = []
                for addr in MeetingBriefBuilder.attendeeAddresses(e, me: me) {
                    let c = PeopleHistory.candidates(store: store, mailbox: "me", address: addr, sentScan: 500,
                                                     recipients: { gate.exposure($0, mailbox: "me", tier: tier) == .content ? $0.toRecipients + $0.ccRecipients : [] })
                    // The brief shows in the calendar window, whose capture guard covers events only: mail whose label
                    // blocks screen capture never feeds it (fail closed).
                    out += (c.received + c.sent).filter { !MailContentPolicy.policy(for: $0, mailbox: "me", engine: engine).preventScreenCapture }
                        .map { ($0, "me") }
                }
                let ps = (ledger?.open() ?? []).prefix(200).map { p in
                    MeetingBriefPromise(promise: p, source: try? store.message(id: p.sourceMessageId))
                }
                return (out, Array(ps))
            }.value
            guard let self, !Task.isCancelled, self.eventId == id else { return }
            do {
                let r = try await a.meetingBrief(MeetingBriefRequest(event: e, eventPolicy: policy, labelName: label, me: me,
                                                                     mail: candidates, promises: promises))
                guard self.eventId == id else { return }
                self.brief = r
            } catch {
                guard self.eventId == id else { return }
                self.error = (error as? AIAssistError)?.description ?? L("The brief couldn't be made.")
            }
            self.busy = false
        }
    }
}

struct MeetingBriefView: View {
    var model: MeetingBriefModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("Brief")).font(.headline)
                Spacer()
                Button { model.close() } label: { NSymbol("xmark") }.buttonStyle(.borderless).help(L("Close the brief"))
            }
            if model.busy { ProgressView().controlSize(.small) }
            if let e = model.error { Text(e).font(.callout).foregroundStyle(.secondary) }
            if let b = model.brief {
                if !b.summary.isEmpty { Text(b.summary).font(.callout) }
                ForEach(Array(b.points.enumerated()), id: \.offset) { _, p in
                    Text("• " + p.text + (p.cites.isEmpty ? "" : " " + p.cites.map { "[\($0)]" }.joined())).font(.callout)
                }
                if !b.agenda.isEmpty {
                    Text(L("Agenda")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(Array(b.agenda.enumerated()), id: \.offset) { i, a in Text("\(i + 1). \(a)").font(.callout) }
                }
                if !b.openItems.isEmpty {
                    Text(L("Open items")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(Array(b.openItems.enumerated()), id: \.offset) { _, o in Text("• " + o).font(.callout) }
                }
                ForEach(b.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                Text(L("AI-generated from %lld messages. Check before relying on it.", b.sources.count))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Grid (working hours, hour labels)

/// CAL02-HOOK (WeekView → GridCanvas): working-hours shading per column and regional hour labels.
@MainActor enum CalendarGridExtras {
    static func offHours(_ cols: [GridColumn]) -> [[Range<Int>]?] {
        let wh = A11yPrefs.shared.mailboxSettings?.workingHours
        return cols.map { WorkingHoursShade.offRanges(wh, day: $0.day, display: .current) }
    }
    static func hourLabels() -> [String] { A11yPrefs.shared.regional.hourLabels() }
}
