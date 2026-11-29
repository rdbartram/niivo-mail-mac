import SwiftUI
import CalendarCore

// CALENDAR: event editor rows (categories, room finder) and the .ics import preview (model: CalendarExtras.swift).

struct EditorCategoryRow: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let x = CalendarExtras.shared
        let chosen = model.editorDraft.categories
        let known = x.categories.map(\.name)
        let all = known + chosen.filter { c in !known.contains { $0.caseInsensitiveCompare(c) == .orderedSame } }
        LabeledContent(L("Categories")) {
            Menu {
                if all.isEmpty { Text(L("No categories in your Outlook list")) }
                ForEach(all, id: \.self) { name in
                    Toggle(name, isOn: Binding(
                        get: { chosen.contains { $0.caseInsensitiveCompare(name) == .orderedSame } },
                        set: { on in
                            var c = model.editorDraft.categories.filter { $0.caseInsensitiveCompare(name) != .orderedSame }
                            if on { c.append(name) }
                            model.editorDraft.categories = c
                        }))
                }
            } label: {
                Text(chosen.isEmpty ? L("None") : chosen.joined(separator: ", ")).lineLimit(1)
            }
            .fixedSize()
        }
        .task { x.loadCategories(model) }
    }
}

struct EditorRoomRow: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let x = CalendarExtras.shared
        LabeledContent(L("Room")) {
            HStack {
                if !model.editorDraft.locationEmail.isEmpty { Text(model.editorDraft.location).lineLimit(1) }
                Button(model.editorDraft.locationEmail.isEmpty ? L("Find a Room…") : L("Change…")) { x.openRooms(model) }
            }
        }
        .sheet(isPresented: Bindable(x).showRooms) { RoomFinderSheet() }
    }
}

struct RoomFinderSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.skin) private var skin
    var body: some View {
        let x = CalendarExtras.shared
        let d = model.editorDraft
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Find a room")).font(skin.sans(NV.Size.title)).foregroundStyle(skin.ink)
            MonoLabel("\(A11yPrefs.shared.regional.dateTime(d.start)) – \(A11yPrefs.shared.regional.shortTime(d.end))", size: NV.Size.labelSm)
            if !x.roomLists.isEmpty {
                Picker(L("Building / list"), selection: Binding(get: { x.roomList ?? "" }, set: { x.selectList($0.isEmpty ? nil : $0, model) })) {
                    Text(L("All rooms")).tag("")
                    ForEach(x.roomLists) { l in Text(l.name).tag(l.emailAddress) }
                }
            }
            if x.loadingRooms { ProgressView().controlSize(.small) }
            if let e = x.roomsError {
                Text(e).font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.danger).fixedSize(horizontal: false, vertical: true)
                NButton(L("Grant access…"), kind: .ghost) { x.grant(Auth.placeScopes, model) { x.openRooms(model) } }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(x.rooms) { r in roomRow(r, busy: x.roomBusy[r.id]) { x.pick(r, model) } }
                }
            }
            .frame(minHeight: 180, maxHeight: 320)
            Text(L("The room is invited as a resource and set as the location; Exchange books it and the room answers."))
                .font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.muted).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button(L("Cancel")) { x.showRooms = false }.modifier(BrandButton()).keyboardShortcut(.cancelAction) }
        }
        .padding(22)
        .frame(width: 420)
        .background(skin.brand ? skin.card : .clear)
    }

    private func roomRow(_ r: Room, busy: Bool?, pick: @escaping () -> Void) -> some View {
        let detail = [r.capacity.map { L("%lld seats", $0) }, r.building, r.floor.map { L("Floor %@", $0) }].compactMap { $0 }.joined(separator: " · ")
        return Button(action: pick) {
            HStack(spacing: 10) {
                NSymbol("building.2", size: 12).foregroundStyle(skin.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.name).font(skin.sans(NV.Size.body)).foregroundStyle(skin.ink)
                    if !detail.isEmpty { MonoLabel(detail, size: NV.Size.labelSm) }
                }
                Spacer()
                if let busy {
                    NLabel(busy ? L("Busy") : L("Free"), systemImage: busy ? "xmark.circle" : "checkmark.circle", size: 10)
                        .font(.caption).foregroundStyle(busy ? .orange : .green)
                }
            }
            .padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(r.name + (busy == true ? L(", busy") : busy == false ? L(", free") : ""))
    }
}

struct ICSImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.skin) private var skin
    var body: some View {
        let x = CalendarExtras.shared
        @Bindable var b = x
        let count = min(x.importEvents.count, 200)
        let invited = x.importEvents.reduce(0) { $0 + $1.attendeeCount }
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Import %@", x.importFileName)).font(skin.sans(NV.Size.title)).foregroundStyle(skin.ink).lineLimit(1)
            if let e = x.importError { Text(e).font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.danger) }
            if !x.importEvents.isEmpty {
                Picker(L("Into"), selection: $b.importCalendarId) {
                    ForEach(model.writableCalendars) { c in Text("\(c.ownerDisplay) · \(c.name)").tag(c.id) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(x.importEvents.prefix(200).enumerated()), id: \.offset) { _, e in row(e) }
                    }
                }
                .frame(minHeight: 120, maxHeight: 300)
                Text(L("Created as new events through the normal sync queue.")
                     + (invited > 0 ? L(" Attendees in the file aren’t added, so nobody is sent an invitation.") : "")
                     + (x.importEvents.count > 200 ? L(" Only the first 200 events are imported.") : ""))
                    .font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.muted).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(L("Cancel")) { x.showImport = false }.modifier(BrandButton()).keyboardShortcut(.cancelAction)
                Spacer()
                Button(count == 1 ? L("Import Event") : L("Import %lld Events", count)) { x.confirmImport(model) }
                    .modifier(BrandButton(kind: .primary, prominent: true)).keyboardShortcut(.defaultAction)
                    .disabled(x.importEvents.isEmpty || x.importCalendarId.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(skin.brand ? skin.card : .clear)
    }

    private func row(_ e: ICSEvent) -> some View {
        let when = e.isAllDay ? L("%@ · all day", A11yPrefs.shared.regional.shortDate(e.start))
            : "\(A11yPrefs.shared.regional.dateTime(e.start)) – \(A11yPrefs.shared.regional.shortTime(e.end))"
        return VStack(alignment: .leading, spacing: 1) {
            Text(e.summary.isEmpty ? L("Imported event") : e.summary).font(skin.sans(NV.Size.body, .medium)).foregroundStyle(skin.ink)
            MonoLabel(when, size: NV.Size.labelSm)
            if e.recurrenceDropped { MonoLabel(L("Repeats — only the first occurrence is imported"), size: NV.Size.labelSm, color: .orange) }
            else if e.repeats != .never { MonoLabel(L("Repeats: %@", L(e.repeats.title)), size: NV.Size.labelSm) }
            if let z = e.unknownZone { MonoLabel(L("Time zone «%@» not recognised — read as this Mac’s time", z), size: NV.Size.labelSm, color: .orange) }
        }
    }
}
