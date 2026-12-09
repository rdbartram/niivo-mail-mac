import SwiftUI
import AppKit
import CalendarCore

/// Entry point is `AppEntry` (ThemePreview.swift), which runs this unless `--theme-preview` is given.
struct CompliantCalendarApp: App {
    // `@State` is a macro in the macOS 27 SDK and its plugin ships only with Xcode; the App is created once,
    // so a plain reference is equivalent here.
    private let model = AppModel()
    @NSApplicationDelegateAdaptor(LifecycleDelegate.self) private var lifecycleDelegate   // LIFECYCLE-HOOK: mailto/.ics, menu bar

    init() {
        AppLifecycle.shared.model = model   // LIFECYCLE-HOOK
        // Allow running the bare SwiftPM binary (no .app bundle) as a proper foreground app.
        // A calendar should always open its window. With a MenuBarExtra in the scene, AppKit's saved state can
        // restore "no windows" (seen after a force-quit), leaving only the menu-bar item. Skip window restoration.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        NSApplication.shared.setActivationPolicy(.regular)
        _ = NiivoFonts.available   // register the bundled brand faces before the first view
        _ = AppUpdater.shared   // UPDATE-HOOK: start Sparkle's scheduler at launch (no-op when not configured / MDM-off)
        // Start with the app, not the window: the menu-bar item must work with the window closed.
        let m = model
        Task { @MainActor in await m.start() }
    }

    var body: some Scene {
        WindowGroup(L("Calendar"), id: "main") {
            RootView()
                .environment(model)
                .task { await model.start() }
                .modifier(OpenWindowCapture())   // LIFECYCLE-HOOK: reopen the main window from the menu bar / URLs
                .frame(minWidth: 1100, minHeight: 700)
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        // With a MenuBarExtra, macOS would otherwise restore "no windows" after a quit with the window closed.
        .defaultLaunchBehavior(.presented)
        .commands {
            ReaderCommands(model: model)   // READER2-HOOK: ⌘P print, ⌥⌘F find in message
            ComposerEditCommands(model: model)   // COMPOSE02: Edit → Emoji & Symbols, Text Direction (Composer02.swift)
            UpdateCommands()   // UPDATE-HOOK: app menu → Check for Updates… (AppUpdater.swift)
            CommandGroup(replacing: .appSettings) {
                Button(L("Settings…")) { model.mail.showSettings = true }.keyboardShortcut(",", modifiers: .command)
                    .disabled(model.trust.hidesContent)
            }
            CommandGroup(after: .newItem) {
              if model.section == .mail {
                // Calendar's ⌘N/⌘E/⌘⌫ present sheets that only exist in the calendar view: route ⌘N to Mail instead.
                Button(L("New Message")) { model.mail.run(.compose) }.keyboardShortcut("n", modifiers: .command)
                    .disabled(!model.mail.started || model.trust.hidesContent)
              } else {
                Button(L("New Event")) { model.newEvent() }.keyboardShortcut("n", modifiers: .command)
                Button(L("Edit Event")) { model.editSelected() }.keyboardShortcut("e", modifiers: .command)
                    .disabled(!(model.selectedEvent.map(model.canEdit) ?? false))
                Button(model.selectedEvent.map { model.removeMode(for: $0) == .cancel ? L("Cancel Meeting…") : (model.removeMode(for: $0) == .decline ? L("Decline Meeting…") : L("Delete Event…")) } ?? L("Delete Event…")) {
                    model.askRemoveSelected()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!(model.selectedEvent.map(model.canRemove) ?? false))
                Divider()
                CalendarExtrasCommands(model: model)   // CALENDAR-HOOK: add calendar, .ics import
              }
            }
            CommandGroup(after: .toolbar) { MailListViewMenu(model: model) }   // LIST-HOOK: density + clean list (MailListLayout.swift)
            CommandGroup(after: .toolbar) { ConversationViewCommands(model: model) }   // THREAD-HOOK: View → Group by Conversation
            CommandGroup(after: .toolbar) { Organise02ViewCommands(model: model) }   // ORG02: bundles, screener, feed / paper trail, run rules
            CommandGroup(after: .toolbar) { AccountViewCommands(model: model) }   // ACCOUNTS-HOOK: View → Account
            CommandMenu(L("Go")) {
                Button(L("Mail")) { DeskModel.shared.go(.mail, model) }.keyboardShortcut("1", modifiers: [.command, .control])   // DESK-HOOK: in the Desk, brings the tile forward
                Button(L("Calendar")) { DeskModel.shared.go(.calendar, model) }.keyboardShortcut("2", modifiers: [.command, .control])
                Divider()
                Button(L("Today")) { model.goToday() }.keyboardShortcut("t", modifiers: .command)
                Button(L("Previous")) { model.shiftWeek(-1) }.keyboardShortcut(.leftArrow, modifiers: .command)
                Button(L("Next")) { model.shiftWeek(1) }.keyboardShortcut(.rightArrow, modifiers: .command)
                Divider()
                Button(L("Find…")) { if model.section == .mail { model.mail.focusSearchToken += 1 } else { model.focusSearchToken += 1 } }.keyboardShortcut("f", modifiers: [.command])
                Divider()
                Button(L("Calendar Grid")) { model.viewMode = .grid }.keyboardShortcut("1", modifiers: [.command, .option])
                Button(L("Schedule")) { model.viewMode = .schedule }.keyboardShortcut("2", modifiers: [.command, .option])
                Button(L("Month")) { model.viewMode = .month }.keyboardShortcut("3", modifiers: [.command, .option])
                Button(L("Agenda")) { model.viewMode = .agenda }.keyboardShortcut("4", modifiers: [.command, .option])
                SecondZoneMenu()   // CALENDAR-HOOK: second time zone in the week/day gutter
                Divider()
                // DESK-HOOK: ⌘1…⌘8 pick Desk surfaces while the Desk shows; the day counts keep ⌘1/3/5/7 in the classic shell.
                let desk = DeskModel.shared.isActive(model)
                Button(L("Day")) { model.dayCount = 1 }.keyboardShortcut(desk ? nil : KeyboardShortcut("1", modifiers: .command))
                Button(L("3 Days")) { model.dayCount = 3 }.keyboardShortcut(desk ? nil : KeyboardShortcut("3", modifiers: .command))
                Button(L("Work Week")) { model.dayCount = 5 }.keyboardShortcut(desk ? nil : KeyboardShortcut("5", modifiers: .command))
                Button(L("Week")) { model.dayCount = 7 }.keyboardShortcut(desk ? nil : KeyboardShortcut("7", modifiers: .command))
                Divider()
                Button(model.overlap ? L("Show Calendars Side by Side") : L("Overlap Calendars")) { model.overlap.toggle() }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                Button(L("Group by Day")) { model.grouping = .byDay; model.overlap = false }.keyboardShortcut("d", modifiers: [.command, .option])
                Button(L("Group by Calendar")) { model.grouping = .byCalendar; model.overlap = false }.keyboardShortcut("c", modifiers: [.command, .option])
                Divider()
                // Outlook keymap (MailBulk.swift) takes ⌘R for Reply in Mail; Sync Now moves to ⌥⌘R there.
                Button(L("Sync Now")) { Task { if model.section == .mail { await model.mail.syncNow() } else { await model.syncNow() } } }
                    .keyboardShortcut("r", modifiers: MailListUI.shared.keymap == .outlook && model.section == .mail ? [.command, .option] : .command)
            }
            CommandMenu(L("Mail")) { MailMenuContent(model: model); OutlookKeymapMenu(model: model); MailA11yMenu(model: model) }   // A11Y-HOOK
            CommandMenu(L("Desk")) { DeskMenuContent(model: model) }   // DESK-HOOK: surfaces ⌘1…⌘8, layouts ⌘\, Desk on/off ⇧⌘D
        }

        // niivo pop-out composer (one active draft, moved — not copied — between pane and window).
        Window(L("Search"), id: "search") { SearchWindowRoot().environment(model).raisesWhenOpened("search") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled).commands { SearchCommands() }   // SEARCH-HOOK
        Window(L("People"), id: "people") { PeopleWindowRoot().environment(model).raisesWhenOpened("people") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled).commands { PeopleCommands() }; Window(L("Tasks"), id: "tasks") { TasksWindowRoot().environment(model).raisesWhenOpened("tasks") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)   // PEOPLE-HOOK (PeopleViews.swift)
        WindowGroup(L("Message"), id: "composer-extra", for: UUID.self) { $id in ExtraComposerWindowRoot(composerId: id).environment(model) }   // COMPOSE2-HOOK: further drafts
            .windowStyle(.titleBar).defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)
        Window(L("Person"), id: "knowledge") { KnowledgePageRoot().environment(model).raisesWhenOpened("knowledge") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)   // PEOPLE-HOOK: person / matter pages
        Window(L("Loop"), id: "loop") { LoopPageRoot().environment(model).raisesWhenOpened("loop") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)   // LOOPS-HOOK: loop page
        Window(L("When"), id: "when") { WhenWindowRoot().environment(model).raisesWhenOpened("when") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled).commands { WorkCommands() }; Window(L("Deep"), id: "deep") { DeepWindowRoot().environment(model).raisesWhenOpened("deep") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)   // WHEN-HOOK / DEEP-HOOK (WhenViews.swift, DeepViews.swift)
        Window(L("Train Triage"), id: "triage-train") { TriageTrainerRoot().environment(model).raisesWhenOpened("triage-train") }.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)   // TRIAGE2-HOOK
        Window(L("Message"), id: "composer") { ComposerWindowRoot().environment(model) }
            .windowStyle(.titleBar)   // standard title bar: traffic lights always visible (hidden one lost the close button)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
            .defaultSize(width: 760, height: 720)

        // Message windows: double-click a row or ⌘O. Several at once.
        WindowGroup(L("Message"), id: "message", for: String.self) { $id in MessageWindowRoot(messageId: id).environment(model) }
            .windowStyle(.titleBar)   // standard title bar: traffic lights always visible (hidden one lost the close button)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
            .defaultSize(width: 820, height: 760)

        // Plain title/symbol: a TimelineView in a status-item label spins the main thread at launch.
        MenuBarExtra {
            MenuBarPanel().environment(model).skinned(model.skin)
        } label: {
            // niivo: the solid ıı as a monochrome template image; other themes keep the status symbol.
            // LIFECYCLE-HOOK: unread Inbox count (a number only, never a sender — the menu bar shows in screen shares).
            let title = [model.menuBarTitle, AppLifecycle.shared.menuBarUnread.map { "✉︎ \($0 > 999 ? "999+" : "\($0)")" }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
            if model.theme.brand { Image(nsImage: NiivoGlyphs.menuBarImage()); Text(title) }
            else { Label(title, systemImage: model.menuBarSymbol) }
        }
        .menuBarExtraStyle(.window)
    }
}

struct RootView: View {
    @FocusState private var searchFocused: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
          if model.trust.hidesContent {
            TrustGateView()
          } else {
            switch model.mode {
            case .loading: ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .needsSignIn: SignInView()
            case .unconfigured where model.calendars.isEmpty: SignInView()
            default:
                Group {
                    if DeskModel.shared.isActive(model) {
                        DeskView()   // DESK-HOOK: the Desk (rail + tiles) is the default niivo main window
                    } else if model.section == .mail && model.theme.brand {
                        MailRootView()   // niivo: own header bar; the posture banner sits inside it
                    } else if model.section == .mail {
                        MailRootView().toolbar { SectionSwitch() }.safeAreaInset(edge: .top, spacing: 0) { PostureBanner() }
                    } else if model.theme.brand {
                        calendarShell   // niivo: own header + sidebar + inspector column
                    } else {
                        calendarSplit.safeAreaInset(edge: .top, spacing: 0) { PostureBanner() }
                    }
                }
                // §17: track the presenting size so the sheet never lays out beyond the window (MailSettingsView.fit).
                .onGeometryChange(for: CGSize.self) { $0.size } action: { model.mail.settingsHost = $0 }
                .sheet(isPresented: Bindable(model.mail).showSettings) { MailSettingsView() }
            }
          }
        }
        // ONBOARDING-HOOK: first-run setup once per account after sign-in (OnboardingViews.swift)
        .sheet(isPresented: Binding(get: { OnboardingModel.shared.presented && !model.trust.hidesContent },   // hidden while locked
                                    set: { if !$0 && !model.trust.hidesContent { OnboardingModel.shared.presented = false } })) {
            OnboardingSheet().environment(model).skinned(model.skin)
        }
        .task(id: "\(model.mode == .live)|\(model.mail.started)|\(model.mail.showSettings)|\(model.trust.hidesContent)") {
            OnboardingModel.shared.autoShowIfNeeded(model)
        }
        .skinned(model.skin)
        .containerBackground(model.skin.brand ? AnyShapeStyle(model.skin.ground) : AnyShapeStyle(.windowBackground), for: .window)
        // Window-level enforcement: exclude the window from screenshots / screen sharing while anything on
        // screen carries a label that forbids capture (Mail also honours the device trust policy).
        .background(WindowSharingGuard(blocked: captureBlocked && !demoCaptureOverride))
        // niivo mail + lock screen: hidden title bar, full-size content, traffic lights inside our header.
        .background(WindowChrome(custom: model.theme.brand))
    }

    private var captureBlocked: Bool {
        if DeskModel.shared.isActive(model) { return DeskModel.shared.captureBlocked(model) }   // DESK-HOOK: union over the tiles
        if model.section == .mail && model.mail.started {
            // Message content is shielded per region (ReaderView.captureShield); the window itself is only withheld
            // when the device trust policy forbids capture altogether.
            return model.trust.blocksScreenCapture
        }
        return model.screenPolicy.preventScreenCapture
    }

    /// niivo calendar: same sheets/alerts as `calendarSplit` (CalendarSheets, DeskViews.swift; the Desk applies it once too).
    @ViewBuilder private var calendarShell: some View {
        CalendarShellView().modifier(CalendarSheets())
    }

    @ViewBuilder private var calendarSplit: some View {
        @Bindable var model = model
                NavigationSplitView {
                    SidebarView()
                        .navigationSplitViewColumnWidth(min: 220, ideal: 250)
                } detail: {
                    Group {
                        if model.isSearching { SearchResultsView() }
                        else { CalendarContent() }   // CALENDAR-HOOK: grid / schedule / month / agenda
                    }
                        .overlay(alignment: .top) {
                            if let b = model.alerts.banner { AlertBannerView(banner: b) }
                        }
                        .searchable(text: Bindable(model).searchText, placement: .toolbar, prompt: L("Search meetings, people, rooms"))
                        .searchFocused($searchFocused)
                        .onChange(of: model.focusSearchToken) { searchFocused = true }
                        .inspector(isPresented: Binding(get: { model.selectedEventId != nil },
                                                        set: { if !$0 { model.selectedEventId = nil } })) {
                            if let e = model.selectedEvent { EventInspector(event: e).inspectorColumnWidth(min: 300, ideal: 340) }
                        }
                }
                .toolbar { SectionSwitch() }
                .toolbar { MainToolbar() }
                .sheet(isPresented: Bindable(model).showEditor) { EventEditor() }
                .sheet(item: Bindable(model).removal) { e in RemoveSheet(event: e) }
                .sheet(isPresented: Bindable(RSVPState.shared).showFromCalendar) { RSVPSheet().environment(model).skinned(model.skin) }   // inspector + event context menu
                .modifier(CalendarExtrasSheets())   // CALENDAR-HOOK
                .alert(L("Couldn’t complete that"), isPresented: Binding(get: { model.writeError != nil }, set: { if !$0 { model.writeError = nil } })) {
                    Button(L("OK")) { model.writeError = nil }
                } message: { Text(model.writeError ?? "") }
                .confirmationDialog(model.calendarMove.map { $0.blocked ? L("Meetings can’t move to another calendar") : L("Move to %@’s calendar?", $0.target.ownerDisplay) } ?? "",
                                    isPresented: Binding(get: { model.calendarMove != nil }, set: { if !$0 { model.calendarMove = nil } }),
                                    presenting: model.calendarMove) { mv in
                    if !mv.blocked { Button(L("Move")) { model.confirmCalendarMove() } }
                    Button(mv.blocked ? L("OK") : L("Cancel"), role: .cancel) { model.calendarMove = nil }
                } message: { mv in
                    Text(mv.blocked ? L("It has attendees: moving it would cancel it for everyone and send a new invitation. Create it in %@’s calendar instead.", mv.target.ownerDisplay)
                                    : L("It’s created in %1$@ · %2$@ and removed from the original calendar.", mv.target.ownerDisplay, mv.target.name))
                }
    }
}

/// Fixture mode only: lets us screenshot the demo. Never honoured with a real tenant.
@MainActor private var demoCaptureOverride: Bool {
    AppModelBox.isFixture && ProcessInfo.processInfo.environment["CC_DEMO_ALLOW_CAPTURE"] == "1"
}
@MainActor enum AppModelBox { static var isFixture = false }

// SignInView: SignInViews.swift (BACKLOG §17)

struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        @Bindable var model = model
        ToolbarItem(placement: .navigation) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(A11yPrefs.shared.regional.template(model.viewMode.isTimeGrid ? model.weekStart : model.anchorDate, "MMMMyyyy"))
                    .font(.title2.weight(.semibold))
                Text(model.viewMode == .month ? L("Month") : model.viewMode == .agenda ? L("Next %lld days", Int(AppModel.agendaDays))
                     : model.dayCount >= 5 ? L("Week %lld", Calendar.current.component(.weekOfYear, from: model.weekStart))
                                         : A11yPrefs.shared.regional.template(model.weekStart, "EEEEd"))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            SyncBadge()
            if model.isFixtureMode {
                Toggle(isOn: $model.simulateOffline) { Label(L("Offline"), systemImage: "wifi.slash") }
                    .toggleStyle(.button).help(L("Fixture mode: simulate losing the network"))
            }
            Picker(L("Days"), selection: $model.dayCount) {
                Text("1").tag(1); Text("3").tag(3); Text("5").tag(5); Text("7").tag(7)
            }
            .pickerStyle(.segmented).fixedSize()
            .accessibilityLabel(L("Days shown: day, three days, work week, week"))
            .help("⌘1 / ⌘3 / ⌘5 / ⌘7")
            Button { model.newEvent() } label: { Label(L("New Event"), systemImage: "plus") }
                .help(L("New event (⌘N) — or drag on an empty slot"))
                .disabled(model.writableCalendars.isEmpty)
            Picker(L("View"), selection: $model.viewMode) {
                ForEach(AppModel.ViewMode.allCases) { v in Label(v.title, systemImage: v.symbol).tag(v) }
            }
            .pickerStyle(.segmented).labelStyle(.iconOnly).fixedSize()
            .help(L("Calendar grid or schedule (rows per calendar, ⌥⌘1 / ⌥⌘2)"))
            Menu {
                Picker(L("Theme"), selection: $model.theme) {
                    ForEach(Theme.all) { t in Label(t.name, systemImage: t.symbol).tag(t) }
                }
                .pickerStyle(.inline)
            } label: { Label(L("Theme"), systemImage: "paintpalette") }
            .help(L("Theme: niivo, Glass, Outlook, Google, Classic"))
            Toggle(isOn: $model.overlap) { Label(L("Overlap"), systemImage: "square.stack") }
                .disabled(model.viewMode != .grid)
                .toggleStyle(.button)
                .help(model.overlap ? L("Calendars overlap in one column per day — click to show them side by side (⌥⌘L)")
                                    : L("Calendars side by side — click to overlap them (⌥⌘L)"))
            Picker(L("Group"), selection: $model.grouping) {
                ForEach(AppModel.Grouping.allCases) { g in Label(g.title, systemImage: g.symbol).tag(g) }
            }
            .pickerStyle(.segmented).labelStyle(.iconOnly).fixedSize()
            .disabled(model.overlap || model.dayCount == 1 || model.viewMode != .grid)
            .help(model.overlap ? L("Grouping applies when calendars are side by side")
                  : L("Group lanes by day (⌥⌘D) or by calendar (⌥⌘C)"))
            ControlGroup {
                Button { model.shiftWeek(-1) } label: { Image(systemName: "chevron.left") }
                Button(L("Today")) { model.goToday() }
                Button { model.shiftWeek(1) } label: { Image(systemName: "chevron.right") }
            }
            Button { Task { await model.syncNow() } } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                .help(L("Sync now (⌘R)"))
        }
    }
}

struct SyncBadge: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack(spacing: 6) {
            switch model.status {
            case .syncing: ProgressView().controlSize(.small); Text(L("Syncing"))
            case .offline: Image(systemName: "icloud.slash").foregroundStyle(.orange); Text(L("Offline — showing cached"))
            case .throttled(let until, _):
                // LIFECYCLE-HOOK: 429 Retry-After. Cache stays on screen, writes stay queued.
                Image(systemName: "tortoise").foregroundStyle(.orange)
                Text(L("Exchange is throttling — until %@", A11yPrefs.shared.regional.shortTime(until)))
                    .help(L("Exchange Online asked us to slow down (HTTP 429 Retry-After). The calendar resumes automatically; changes stay queued."))
            case .needsSignIn(let claims):
                // LIFECYCLE-HOOK: CAE claims challenge (or a refused token) after the one silent re-auth.
                Image(systemName: "person.badge.key").foregroundStyle(.red)
                Text(claims != nil ? L("Your organisation asks you to sign in again") : L("Sign-in required"))
                    .help(claims != nil
                          ? L("Continuous Access Evaluation: your session was revoked or a policy changed. The calendar resumes after you sign in; changes stay queued.")
                          : L("Microsoft 365 no longer accepts this session. The calendar resumes after you sign in; changes stay queued."))
                Button(model.calendarReauthInFlight ? L("Signing in…") : L("Sign in again")) { Task { await model.calendarSignInAgain() } }
                    .controlSize(.small).disabled(model.calendarReauthInFlight)
                if let e = model.calendarReauthError { Text(e).foregroundStyle(.red) }
            case .error(let m): Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red); Text(L("Sync error")).help(m)
            case .idle(let d):
                Image(systemName: "checkmark.icloud").foregroundStyle(.green)
                if let d { Text(L("Synced %@", { let f = RelativeDateTimeFormatter(); f.locale = Loc.locale; return f.localizedString(for: d, relativeTo: .now) }())) } else { Text(L("Up to date")) }
            }
            if model.pending > 0 {
                Text(L("%lld pending", Int(model.pending))).padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.orange.opacity(0.2), in: Capsule())
            }
            if model.screenPolicy.preventScreenCapture {
                Image(systemName: "eye.slash").foregroundStyle(.secondary).help(L("Screen capture blocked by sensitivity label"))
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 8)
    }
}

/// Sets NSWindow.sharingType. `.none` asks the window server to omit the window from captures.
/// Caveat (see FINDINGS): ScreenCaptureKit on recent macOS may not honour this — best-effort control.
struct WindowSharingGuard: NSViewRepresentable {
    var blocked: Bool
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { v.window?.sharingType = blocked ? .none : .readOnly }
    }
}

extension Color {
    init(hex: String?, fallback: Color = .accentColor) {
        guard let hex, let v = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) else {
            self = fallback; return
        }
        self = Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Mail menu: every triage shortcut. Bare-letter keys are handled by the mail view (a menu key equivalent without
/// modifiers would swallow typing in search and the composer), so their hints are shown in the titles.
struct MailMenuContent: View {
    var model: AppModel
    @Environment(\.openWindow) private var openWindow   // TRIAGE2-HOOK: Train Triage…
    var body: some View {
        let mail = model.mail
        let enabled = model.section == .mail && mail.started && !model.trust.hidesContent
        Button(L("Re-triage Inbox (AI)")) { mail.ai.retriage() }.keyboardShortcut("t", modifiers: [.command, .control, .shift])
            .disabled(!enabled || !mail.ai.enabled)
        Button(L("Train Triage…")) { WindowFront.shared.open("triage-train", openWindow) }.keyboardShortcut("l", modifiers: [.command, .control, .shift])   // TRIAGE2-HOOK
            .disabled(!enabled || !mail.ai.usesConversationTriage)
        Divider()
        ForEach(MailKeymap.groups, id: \.title) { g in
            ForEach(g.commands) { c in
                if c == .palette {
                    Button(c.title) { mail.run(c) }.keyboardShortcut("k", modifiers: .command).disabled(!enabled)
                } else if c == .cheatSheet {
                    Button(c.title) { mail.run(c) }.keyboardShortcut("/", modifiers: .command).disabled(!enabled)
                } else if c == .settings || c == .sync {
                    Button("\(c.title)  (\(c.hint))") { mail.run(c) }.disabled(!enabled)
                } else {
                    Button("\(c.title)  (\(c.hint))") { mail.run(c) }
                        .disabled(!enabled || (c.needsSelection && mail.selectedRow == nil))
                }
            }
            Divider()
        }
        Button(L("Lock Now")) { model.trust.lockNow() }.keyboardShortcut("l", modifiers: [.command, .control])
        if model.isFixtureMode {
            Divider()
            Button("Debug: Simulate Remote Wipe (fixtures, in-memory)") { model.simulateRemoteWipe() }
                .disabled(model.trust.isWiped)
        }
    }
}
