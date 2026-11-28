import Foundation

// COMPOSE02 send race: a draft must never be saved or sent with an image that hasn't been through the image-size
// pass (un-resized, GPS still in it). Two pieces, both in MailCore so CoreSelfTest pins them:
//  * `ComposerSaveChain`: the composer's serial save queue. Every job (autosave, the image-size pass, anything queued)
//    runs one after another, and `prepare` runs right before EVERY job, so whatever is in the composer at that moment
//    is processed before a draft is built from it. `settle()` (what send awaits) queues one more prepared job and
//    waits for it: it returns only after every job queued before it, and after a final pass over what is attached
//    now, so an image attached a moment before Send — whose own pass hasn't even been scheduled — is covered too.
//  * `ImageSendBook`: the per-composer image pass (originals of changed images, the size each id was made for).

@MainActor
public final class ComposerSaveChain {
    private var tail: Task<Bool, Never>?
    /// Runs before every job (the image-size pass). nil = nothing to prepare.
    public var prepare: (@MainActor () async -> Void)?
    public init() {}

    /// Runs `work` after every job queued before it, with `prepare` first. Unstructured: not cancelled with the caller.
    @discardableResult
    public func run(_ work: @escaping @MainActor () async -> Bool) async -> Bool {
        let prev = tail
        let t = Task { @MainActor [weak self] in
            _ = await prev?.value
            await self?.prepare?()
            return await work()
        }
        tail = t
        return await t.value
    }

    /// What send awaits: every queued job has finished and the composer's current content has been prepared.
    public func settle() async { await run { true } }
}

@MainActor
public final class ImageSendBook {
    private var originals: [UUID: OutgoingAttachment] = [:]
    private var applied: [UUID: ImageSendSize] = [:]
    public init() {}

    /// Images in `list` not yet made for `size` (what a send would otherwise carry unprocessed).
    public func pending(_ list: [OutgoingAttachment], size: ImageSendSize) -> [OutgoingAttachment] {
        list.filter { ComposerImageResize.handles($0) && applied[$0.id] != size }
    }

    /// The attachment as it should go out at `size` (ImageIO detached, off the main thread), nil = keep `a` as it is.
    public func convert(_ a: OutgoingAttachment, size: ImageSendSize) async -> OutgoingAttachment? {
        let orig = originals[a.id] ?? a
        let out = await Task.detached(priority: .userInitiated) { ComposerImageResize.apply(size, to: orig) }.value
        let next = out ?? orig
        originals.removeValue(forKey: a.id); applied.removeValue(forKey: a.id)
        if next.id != orig.id { originals[next.id] = orig }   // only changed images keep their original
        applied[next.id] = size
        return next.id == a.id ? nil : next
    }

    /// Drops bookkeeping for ids no longer in the composer.
    public func prune(keeping ids: Set<UUID>) {
        originals = originals.filter { ids.contains($0.key) }; applied = applied.filter { ids.contains($0.key) }
    }
}
