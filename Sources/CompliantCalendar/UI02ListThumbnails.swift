import SwiftUI
import AppKit
import PDFKit
import CalendarCore
import MailCore

// UI02: attachment thumbnails in message-list rows. View ▸ Attachment Previews in List (default OFF: it downloads
// attachments). Decisions are MailCore's (`ListThumbnailGate`, `LRUCache`, `AsyncLimiter`, `ScrollPace`,
// UI02ListThumbnails.swift); this file renders and owns the lifecycle.
//  * Only rows on screen: the strip's `.task` starts on appear and is cancelled when the row scrolls away.
//  * Gate first, every time (before the cache too), and again after every await; a gated row shows a generic file icon
//    and causes no network call (neither the attachment list nor the bytes).
//  * At most two fetches at once, none while the reader needs the network or while the list scrolls fast.
//  * Bytes are decoded off the main actor and dropped; only small thumbnails stay, in memory (LRU, 200), never on disk.
//    `clear()` on lock, wipe, sign-out (ReaderExtras.dropAll, AppModel.suspendForLock) and when the toggle goes off.

@MainActor @Observable
final class ListThumbnailStore {
    static let shared = ListThumbnailStore()
    static let enabledKey = "mail.listAttachmentPreviews"
    static let cacheSize = 200
    /// Requested pixel size (about twice the 36 pt tile).
    static let thumbPixels = 96

    var enabled = UserDefaults.standard.bool(forKey: ListThumbnailStore.enabledKey) {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if !enabled { clear() }
        }
    }

    @ObservationIgnored private var images = LRUCache<String, NSImage>(capacity: ListThumbnailStore.cacheSize)
    @ObservationIgnored private var lists = LRUCache<String, [AttachmentInfo]>(capacity: ListThumbnailStore.cacheSize)
    @ObservationIgnored private var failed = LRUCache<String, Bool>(capacity: ListThumbnailStore.cacheSize)
    @ObservationIgnored private var slots = LRUCache<String, UI02ThumbSlot>(capacity: ListThumbnailStore.cacheSize)
    @ObservationIgnored private let limiter = AsyncLimiter(limit: 2)
    @ObservationIgnored private var pace = ScrollPace()
    @ObservationIgnored private(set) var generation = 0

    private init() {}

    static func key(_ messageId: String, _ attachmentId: String) -> String { messageId + "#" + attachmentId }

    func clear() {
        generation += 1
        for k in slots.keys { slots.peek(k)?.phase = .pending }   // views still holding a slot show nothing cached
        images.removeAll(); lists.removeAll(); failed.removeAll(); slots.removeAll()
    }

    /// The row strip's state holder. Non-observed storage: creating one from a body doesn't invalidate anything.
    func slot(_ messageId: String) -> UI02ThumbSlot {
        if let s = slots.peek(messageId) { return s }
        let s = UI02ThumbSlot()
        slots.set(messageId, s)
        return s
    }

    func rowAppeared() { pace.rowAppeared() }

    // MARK: gate

    func allowed(_ row: MailRow, _ app: AppModel) -> Bool {
        guard enabled, !app.trust.hidesContent else { return false }
        let mail = app.mail
        let own: ContentPolicy? = row.thread != nil ? mail.policy(for: row.message, mailbox: row.mailbox) : nil
        return ListThumbnailGate.allows(row.message, policy: row.policy, ownPolicy: own,
                                        device: AttachmentController.device(app), enabled: true)
    }

    /// The row's policy may have tightened while we waited: decide again on the message as it is now.
    private func stillAllowed(_ row: MailRow, _ app: AppModel, gen: Int) -> Bool {
        guard gen == generation, !Task.isCancelled else { return false }
        var now = row
        now.policy = app.mail.policy(for: row.message, mailbox: row.mailbox)
        return allowed(row, app) && allowed(now, app)
    }

    /// Reader quiet and the list not flying past.
    private func waitForCalm() async -> Bool {
        while !ForegroundMailActivity.isQuiet(for: ListThumbnailGate.readerQuiet) || pace.isFast() {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return false }
        }
        return true
    }

    // MARK: attachment list (metadata) and thumbnails

    func cachedList(_ row: MailRow) -> [AttachmentInfo]? {
        row.message.attachments.isEmpty ? lists.get(row.id) : row.message.attachments
    }

    func cachedImage(_ row: MailRow, _ a: AttachmentInfo) -> NSImage? { images.get(Self.key(row.id, a.id)) }

    /// File-attachment metadata: from the row when it carries it, else one Graph listing (paced like the bytes).
    func attachments(_ row: MailRow, _ app: AppModel) async -> [AttachmentInfo]? {
        guard allowed(row, app) else { return nil }
        if let l = cachedList(row) { return l }
        guard let src = app.mail.bodyPrefetchSource as? AttachmentTextSource else { return nil }
        let gen = generation
        guard await waitForCalm(), stillAllowed(row, app, gen: gen) else { return nil }
        guard await limiter.acquire() else { return nil }
        let got: [AttachmentInfo]? = stillAllowed(row, app, gen: gen)
            ? (try? await src.attachmentLists(ids: [row.id], mailbox: row.mailbox))?.lists[row.id] : nil
        await limiter.release()
        guard stillAllowed(row, app, gen: gen) else { return nil }
        if let got { lists.set(row.id, got) }   // a failed listing (offline, throttled) is retried on the next appear
        return got
    }

    func thumbnail(_ row: MailRow, _ a: AttachmentInfo, _ app: AppModel) async -> NSImage? {
        let k = Self.key(row.id, a.id)
        guard allowed(row, app), ListThumbnailGate.isThumbnailable(a) else { return nil }
        if let i = images.get(k) { return i }
        guard failed.peek(k) == nil else { return nil }
        let gen = generation
        guard await waitForCalm(), stillAllowed(row, app, gen: gen) else { return nil }
        guard await limiter.acquire() else { return nil }
        let (img, fetched) = await fetchAndDecode(row, a, app, gen: gen)   // never throws: the slot is always released
        await limiter.release()
        guard stillAllowed(row, app, gen: gen) else { return nil }
        if let img { images.set(k, img) } else if fetched { failed.set(k, true) }   // undecodable: icon, no refetch
        return img
    }

    private func fetchAndDecode(_ row: MailRow, _ a: AttachmentInfo, _ app: AppModel, gen: Int) async -> (NSImage?, fetched: Bool) {
        guard stillAllowed(row, app, gen: gen), let fetcher = app.mail.sync?.attachments else { return (nil, false) }
        guard let data = try? await fetcher.attachmentBytes(messageId: row.id, attachmentId: a.id, mailbox: row.mailbox) else { return (nil, false) }
        guard ListThumbnailGate.acceptsFetched(data.count), stillAllowed(row, app, gen: gen) else { return (nil, true) }
        let kind = AttachmentPreviewKind.kind(name: a.name, contentType: a.contentType)
        let px = Self.thumbPixels
        let box = await Task.detached(priority: .utility) { () -> ImageBox in
            switch kind {
            case .image: return ImageBox(AttachmentPreviewStore.imageThumbnail(data, maxPixel: px))
            case .pdf:
                let side = CGFloat(px)
                return ImageBox(PDFDocument(data: data)?.page(at: 0)?.thumbnail(of: NSSize(width: side, height: side * 1.3), for: .cropBox))
            default: return ImageBox(nil)
            }
        }.value
        return (box.image, true)
    }
}

struct UI02ThumbTile: Identifiable {
    var a: AttachmentInfo
    var image: NSImage?
    let isPDF: Bool
    let name: String
    var id: String { a.id }
    init(a: AttachmentInfo, image: NSImage?) {
        self.a = a; self.image = image
        isPDF = AttachmentPreviewKind.kind(name: a.name, contentType: a.contentType) == .pdf
        name = AttachmentFiles.safeName(a.name)
    }
}
enum UI02ThumbPhase { case pending, generic, tiles([UI02ThumbTile], more: Int) }

@MainActor @Observable final class UI02ThumbSlot {
    var phase: UI02ThumbPhase = .pending
}

/// An NSImage made off the main actor, handed over once (never shared or mutated afterwards).
private struct ImageBox: @unchecked Sendable {
    let image: NSImage?
    init(_ i: NSImage?) { image = i }
}

// MARK: - Views

/// Under the row (ListRowContent). Nothing at all while the setting is off.
struct UI02ListRowThumbs: View {
    var row: MailRow
    var body: some View {
        if ListThumbnailStore.shared.enabled {
            if row.message.hasAttachments || !row.message.attachments.isEmpty {
                UI02ThumbStrip(row: row)
            } else {
                Color.clear.frame(height: 0).onAppear { ListThumbnailStore.shared.rowAppeared() }   // scroll pace only
            }
        }
    }
}

private struct UI02ThumbStrip: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var row: MailRow

    /// Per-row observable slot from the store (this target avoids `@State`: CLT ships no SwiftUI macro plugin). Each
    /// strip observes only its own slot, so a thumbnail landing re-renders one row, not the list.
    private var slot: UI02ThumbSlot { ListThumbnailStore.shared.slot(row.id) }

    private var taskKey: String {
        let m = row.message, p = row.policy
        return [m.id, m.labelId ?? "-", "\(m.isPrivate)", "\(p.redactDetails)", "\(p.bodyIsProtected)", "\(p.allowCopy)",
                "\(app.trust.effectivePolicy(forAccount: app.focusedAccountId).allowAttachmentsDownload)", "\(ListThumbnailStore.shared.generation)"].joined(separator: "|")
    }

    var body: some View {
        let prefs = A11yPrefs.shared.prefs
        let b = skin.brand
        let spacing: CGFloat = prefs.density == .compact ? 8 : 10
        let avatar = ListRowLayout.showsAvatar(prefs.density, clean: prefs.cleanList, avatarsOn: MailOrg2.shared.showAvatars)
        let lead = (b ? 14 : 10) + (b ? 6 : 7) + spacing + (avatar ? (prefs.density == .roomy ? 30 : 24) + spacing : 0)
        HStack(spacing: 6) {
            // Fail closed before the task re-runs: a cached strip never shows for a row the gate now refuses.
            let ok = ListThumbnailGate.allows(row.message, policy: row.policy, device: AttachmentController.device(app), enabled: true)
            switch ok ? slot.phase : .generic {
            case .pending, .generic: genericTile
            case .tiles(let tiles, let more):
                ForEach(tiles) { t in tile(t) }
                if more > 0 {
                    Text("+\(more)").font(b ? skin.mono(NV.Size.labelSm) : .caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(height: 36)
        .padding(.leading, lead).padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Attachments"))
        .onAppear { ListThumbnailStore.shared.rowAppeared() }
        .task(id: taskKey) { await load() }
    }

    private var genericTile: some View {
        RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 36, height: 36)
            .overlay { Image(systemName: "doc").font(.system(size: 14, weight: .light)).foregroundStyle(.secondary) }
    }

    private func tile(_ t: UI02ThumbTile) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
            if let i = t.image {
                Image(nsImage: i).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: t.isPDF ? "doc.richtext" : "photo").font(.system(size: 14, weight: .light)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.separator, lineWidth: 0.5) }
        .help(t.name)
    }

    private func load() async {
        let s = ListThumbnailStore.shared
        let slot = self.slot
        guard s.allowed(row, app) else { slot.phase = .generic; return }   // gated: icon, no network
        guard let list = await s.attachments(row, app), !Task.isCancelled else {
            if !Task.isCancelled { slot.phase = .generic }
            return
        }
        let pick = ListThumbnailGate.pick(list)
        guard !pick.shown.isEmpty else { slot.phase = .generic; return }
        var tiles = pick.shown.map { UI02ThumbTile(a: $0, image: s.cachedImage(row, $0)) }
        slot.phase = .tiles(tiles, more: pick.more)
        for i in tiles.indices where tiles[i].image == nil {
            guard !Task.isCancelled else { return }
            if let img = await s.thumbnail(row, tiles[i].a, app) {
                tiles[i].image = img
                slot.phase = .tiles(tiles, more: pick.more)
            }
        }
        if !s.allowed(row, app) { slot.phase = .generic }
    }
}

// MARK: - View menu

struct UI02ViewMenuItems: View {
    var model: AppModel
    var body: some View {
        @Bindable var s = ListThumbnailStore.shared
        Toggle(L("Attachment Previews in List"), isOn: $s.enabled)
            .help(L("Downloads image and PDF attachments of the rows on screen to show small previews. Off for labels that don't allow it."))
        Button(L("Customise Toolbar…")) { model.section = .mail; MailToolbarPrefs.shared.showCustomise = true }
    }
}
