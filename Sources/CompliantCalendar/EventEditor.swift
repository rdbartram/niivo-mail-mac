import SwiftUI
import CalendarCore

/// New / edit event sheet. What it can change follows the same rules as the grid (organiser, write access,
/// policy), and it says out loud when saving will email people or act on someone else's behalf.
struct EventEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.skin) private var skin

    var body: some View {
        @Bindable var m = model
        let isNew = model.editorOriginal == nil
        let cal = model.calendars.first { $0.id == model.editorDraft.calendarId }
        let policy = model.editorOriginal.map { model.policy(for: $0) }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let cal { OwnerBadge(calendar: cal, tint: model.tint(cal), size: 28) }
                VStack(alignment: .leading, spacing: 1) {
                    if skin.brand {
                        MonoLabel(cal.map { "\($0.ownerDisplay) · \($0.name)" } ?? L("Calendar"), bracket: true)
                        Text(isNew ? L("New event.") : L("Edit event.")).font(skin.sans(NV.Size.title)).tracking(skin.titleTrack(NV.Size.title))
                    } else {
                        Text(isNew ? L("New Event") : L("Edit Event")).font(.title3.weight(.semibold))
                        if let cal { Text("\(cal.ownerDisplay) · \(cal.name)").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                Spacer()
            }
            .padding([.horizontal, .top], 20).padding(.bottom, 12)

            Form {
                if let o = model.editorOriginal, o.seriesMasterId != nil {
                    Picker(L("Change"), selection: $m.editorScope) {
                        Text(L("This occurrence")).tag(AppModel.SeriesScope.occurrence)
                        Text(L("All occurrences")).tag(AppModel.SeriesScope.series)
                    }
                    .pickerStyle(.segmented)
                }
                TextField(L("Title"), text: $m.editorDraft.subject, prompt: Text(L("Title")))
                    .font(.title3)
                if isNew {
                    Picker(L("Calendar"), selection: $m.editorDraft.calendarId) {
                        ForEach(model.writableCalendars) { c in Text("\(c.ownerDisplay) · \(c.name)").tag(c.id) }
                    }
                }
                Toggle(L("All day"), isOn: $m.editorDraft.isAllDay)
                DatePicker(L("Starts"), selection: $m.editorDraft.start,
                           displayedComponents: model.editorDraft.isAllDay ? [.date] : [.date, .hourAndMinute])
                    .mailboxPickerLocale()
                DatePicker(L("Ends"), selection: $m.editorDraft.end, in: model.editorDraft.start...,
                           displayedComponents: model.editorDraft.isAllDay ? [.date] : [.date, .hourAndMinute])
                    .mailboxPickerLocale()
                if isNew {
                    Picker(L("Repeat"), selection: $m.editorDraft.repeats) {
                        ForEach(EventDraft.Repeat.allCases, id: \.self) { Text(L($0.title)).tag($0) }
                    }
                }
                TextField(L("Location"), text: $m.editorDraft.location)
                if isNew || !(model.editorOriginal?.onlineMeetingURL != nil) {
                    Toggle(L("Teams meeting"), isOn: $m.editorDraft.isOnlineMeeting)
                } else {
                    LabeledContent(L("Online meeting")) { Text(L("Join link kept")).foregroundStyle(.secondary) }
                }
                Picker(L("Show as"), selection: $m.editorDraft.showAs) {
                    Text(L("Busy")).tag(ShowAs.busy); Text(L("Tentative")).tag(ShowAs.tentative)
                    Text(L("Free")).tag(ShowAs.free); Text(L("Out of office")).tag(ShowAs.oof)
                    Text(L("Working elsewhere")).tag(ShowAs.workingElsewhere)
                }
                EditorRoomRow()       // CALENDAR-HOOK: room finder
                EditorCategoryRow()   // CALENDAR-HOOK: categories
                Toggle(L("Private"), isOn: $m.editorDraft.isPrivate)
                    .help(L("Hidden from delegates and people you share your calendar with"))

                Section {
                    ForEach(model.editorDraft.attendees, id: \.address) { a in
                        let busy = model.editorConflicts.contains(a.address)
                        let known = model.editorFreeBusy[a.address] != nil
                        HStack {
                            NSymbol("person.crop.circle", size: 13).foregroundStyle(.secondary)
                            Text(a.name.isEmpty ? a.address : "\(a.name) <\(a.address)>").lineLimit(1)
                            Spacer()
                            if known {
                                NLabel(busy ? L("Busy") : L("Free"), systemImage: busy ? "exclamationmark.circle.fill" : "checkmark.circle", size: 10)
                                    .font(.caption).foregroundStyle(busy ? .orange : .green)
                            }
                            Button { model.editorDraft.attendees.removeAll { $0.address == a.address } } label: {
                                NSymbol("minus.circle", size: 13, label: L("Remove attendee"))
                            }.buttonStyle(.borderless)
                        }
                    }
                    TextField(L("Add attendee (email)"), text: $m.attendeeDraft)
                        .onSubmit { model.addAttendee() }
                    FindTimeSection()   // ORG2-HOOK: Find a time (FindTime.swift)
                    if !model.editorFreeBusy.isEmpty {
                        AvailabilityStrip(day: model.editorDraft.start, start: model.editorDraft.start, end: model.editorDraft.end,
                                          rows: model.editorDraft.attendees.map { a in (a.name.isEmpty ? a.address : a.name, model.editorFreeBusy[a.address] ?? []) })
                    }
                } header: {
                    Text(L("Attendees"))
                } footer: {
                    if !model.editorFreeBusy.isEmpty {
                        Text(L("Free/busy only — subjects are never fetched. Not stored on this Mac.")).font(.caption2).foregroundStyle(.tertiary)
                    }
                }

                if isNew {
                    Section(L("Notes")) { TextEditor(text: $m.editorDraft.notes).frame(minHeight: 60) }
                } else if let o = model.editorOriginal, let p = o.bodyPreview, !p.isEmpty {
                    Section(L("Notes")) {
                        Text(p).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        Text(L("Notes keep their formatting and join links; edit them in Outlook.")).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(skin.brand ? .hidden : .automatic)
            .modifier(BrandToggles())
            .onChange(of: model.editorDraft.start) { model.refreshEditorFreeBusy() }

            notices(cal: cal, policy: policy, isNew: isNew)

            HStack {
                Button(L("Cancel"), role: .cancel) { model.showEditor = false }
                    .modifier(BrandButton()).keyboardShortcut(.cancelAction)
                Spacer()
                Button(model.editorSendsMail ? (isNew ? L("Send") : L("Send Update")) : L("Save")) { model.saveEditor() }
                    .modifier(BrandButton(kind: .primary, prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.editorDraft.subject.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(20)
        }
        .frame(width: 480, height: 680)
        .background(skin.brand ? skin.card : .clear)
    }

    @ViewBuilder private func notices(cal: CalendarInfo?, policy: ContentPolicy?, isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let cal, cal.access != .own, !model.editorDraft.attendees.isEmpty {
                notice("paperplane", L("Invitations go out on behalf of %@.", cal.ownerDisplay))
            } else if model.editorSendsMail {
                notice("paperplane", isNew ? L("Attendees will get an invitation.") : L("Attendees will get an update."))
            }
            // PURVIEW-HOOK: new meeting → picker (policy default); organiser's edit → picker from the current label with
            // the composer's downgrade justification; otherwise the label is shown read-only.
            if !model.compliance.availableLabels().isEmpty || policy?.label != nil {
                PurviewMeetingLabelRow(access: model.editorLabelAccess)
            }
            if model.editorScope == .series {
                notice("repeat", L("Changes every occurrence. Times shift by the same amount; moving the series to another day is done in Outlook."))
            }
            if policy?.bodyIsProtected == true { notice("lock.shield", L("Encrypted content stays as it is; only time and place change here.")) }
        }
        .padding(.horizontal, 20)
    }

    private func notice(_ icon: String, _ text: String) -> some View {
        NLabel(text, systemImage: icon, size: skin.brand ? NV.Size.bodySm : 10).font(skin.brand ? skin.sans(NV.Size.bodySm) : .caption).foregroundStyle(.secondary)
    }
}

/// Delete / Cancel meeting / Decline — Exchange does three different things, the sheet says which.
struct RemoveSheet: View {
    @Environment(AppModel.self) private var model
    var event: CalendarEvent

    var body: some View {
        @Bindable var m = model
        let mode = model.removeMode(for: event)
        let cal = model.calendar(for: event)
        let p = model.policy(for: event)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                NSymbol(mode == .delete ? "trash" : (mode == .cancel ? "calendar.badge.minus" : "xmark.circle"), size: 17)
                    .foregroundStyle(.red)
                Text(mode == .delete ? L("Delete event?") : (mode == .cancel ? L("Cancel meeting?") : L("Decline meeting?")))
                    .font(.title3.weight(.semibold))
            }
            Text(p.redactDetails ? L("Private appointment") : event.subject).font(.headline)
            if event.seriesMasterId != nil {
                Picker("", selection: $m.removalScope) {
                    Text(L("This occurrence")).tag(AppModel.SeriesScope.occurrence)
                    Text(L("Whole series")).tag(AppModel.SeriesScope.series)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            Text(explanation(mode, cal) + (model.removalScope == .series && event.seriesMasterId != nil ? L(" This applies to every occurrence.") : ""))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if mode != .delete {
                TextField(mode == .cancel ? L("Message to attendees (optional)") : L("Message to the organiser (optional)"),
                          text: $m.removalComment, axis: .vertical)
                    .lineLimit(2...4).textFieldStyle(.roundedBorder)
            }
            HStack {
                Button(L("Keep")) { model.removal = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(mode == .delete ? L("Delete") : (mode == .cancel ? L("Send Cancellation") : L("Decline")), role: .destructive) {
                    model.confirmRemove()
                }
                .buttonStyle(.borderedProminent).tint(.red).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private func explanation(_ mode: RemoveMode, _ cal: CalendarInfo?) -> String {
        let onBehalf = cal.map { $0.access == .own ? "" : L(" on behalf of %@", $0.ownerDisplay) } ?? ""
        switch mode {
        case .delete: return cal == nil || cal?.access == .own ? L("It will be removed from your calendar. Nobody is notified.") : L("It will be removed from %@’s calendar. Nobody is notified.", cal?.ownerDisplay ?? "")
        case .cancel: return L("All %1$lld attendees get a cancellation%2$@, and it’s removed from every calendar.", event.attendees.count, onBehalf)
        case .decline: return L("The organiser (%1$@) is told you declined%2$@, and it’s removed from this calendar.", event.organizer ?? L("unknown"), onBehalf)
        }
    }
}

/// Outlook-style mini scheduling assistant: 07–19 h, each attendee's busy blocks, the drafted slot outlined.
struct AvailabilityStrip: View {
    var day: Date, start: Date, end: Date
    var rows: [(String, [FreeBusySlot])]
    private let from = 7, to = 19

    var body: some View {
        let c = Calendar.current
        let d0 = c.date(bySettingHour: from, minute: 0, second: 0, of: day)!
        let span = Double((to - from) * 3600)
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 6) {
                    Text(row.0).font(.caption2).lineLimit(1).frame(width: 80, alignment: .leading)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.5))
                            ForEach(Array(row.1.enumerated()), id: \.offset) { _, s in
                                let x0 = max(0, s.start.timeIntervalSince(d0) / span), x1 = min(1, s.end.timeIntervalSince(d0) / span)
                                if x1 > x0 {
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(s.status == .tentative ? Color.blue.opacity(0.35) : (s.status == .oof ? Color.purple.opacity(0.6) : Color.blue.opacity(0.7)))
                                        .frame(width: g.size.width * (x1 - x0)).offset(x: g.size.width * x0)
                                }
                            }
                            let a = max(0, start.timeIntervalSince(d0) / span), b = min(1, end.timeIntervalSince(d0) / span)
                            if b > a {
                                RoundedRectangle(cornerRadius: 2).strokeBorder(Color.accentColor, lineWidth: 1.5)
                                    .frame(width: max(g.size.width * (b - a), 2)).offset(x: g.size.width * a)
                            }
                        }
                    }
                    .frame(height: 12)
                }
            }
            HStack {
                Spacer().frame(width: 86)
                Text("\(from):00").font(.system(size: 9)).foregroundStyle(.tertiary)
                Spacer()
                Text("13:00").font(.system(size: 9)).foregroundStyle(.tertiary)
                Spacer()
                Text("\(to):00").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}
