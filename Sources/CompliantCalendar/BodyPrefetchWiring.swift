import Foundation
import MailCore
import TrustCore

// PREFETCH-HOOK: background body prefetch (MailCore/BodyPrefetch.swift), started from `MailModel.afterOpen` once the
// first sync pass is done and cancelled in `clearAfterWipe` (app lock, sign-out, wipe). Live accounts only: the source
// is set by `startLive`, never by `startFixtures`.
extension MailModel {
    func startBodyPrefetch() {
        bodyPrefetchTask?.cancel(); bodyPrefetchTask = nil
        guard !isFixtures, let source = bodyPrefetchSource, let store else { return }
        let fetcher = BodyPrefetcher(store: store, source: source)
        // ATTACH-TEXT: attachment text follows the bodies (it only takes messages whose body is stored).
        let attFetcher = (source as? AttachmentTextSource).map { AttachmentTextPrefetcher(store: store, source: $0) }
        bodyPrefetchTask = Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                // Trust policy, mailboxes and throttling are read fresh every pass (policy can tighten at any time).
                guard let p = await MainActor.run(body: { [weak self] in self?.bodyPrefetchInputs() }) else { return }
                var worked = false
                if let p { worked = await fetcher.pass(mailboxes: p.mailboxes, gate: p.gate, windowDays: p.windowDays,
                                                         throttledUntil: p.throttled).stored > 0 }
                if let p, let attFetcher, !Task.isCancelled {
                    let a = await attFetcher.pass(mailboxes: p.mailboxes, gate: AttachmentTextGate(body: p.gate, device: p.device),
                                                  windowDays: p.windowDays, throttledUntil: p.throttled)
                    if a.examined > 0 { worked = true }
                    if a.downloads > 0 { PerfLog.count("attachText.pass examined/text/files/refused", [a.examined, a.withText, a.downloads, a.refusedFiles]) }
                }
                try? await Task.sleep(for: worked ? .seconds(30) : .seconds(600))
            }
        }
    }

    struct BodyPrefetchInputs: Sendable {
        var mailboxes: [String]; var gate: BodyPrefetchGate; var windowDays: Int; var throttled: [String: Date]
        var device: AttachmentDeviceRules
    }

    /// nil inner value = skip this pass (content hidden, sign-in needed); nil outer (from the caller) = model gone.
    func bodyPrefetchInputs() -> BodyPrefetchInputs?? {
        guard store != nil, !isFixtures else { return .some(nil) }
        if ai.app?.trust.hidesContent ?? true || AppLifecycle.shared.mailNeedsSignIn { return .some(nil) }
        let t = ai.trustPolicy
        return .some(BodyPrefetchInputs(mailboxes: mailboxes,
                                        gate: BodyPrefetchGate(allowOfflineBodies: t.allowOfflineBodies,
                                                               allowOfflineBodiesForLabelled: t.allowOfflineBodiesForLabelled),
                                        windowDays: min(maxWindowDays, t.cacheWindowMaxDays), throttled: status.throttledUntil,
                                        device: AttachmentDeviceRules(allowDownload: t.allowAttachmentsDownload, allowCopyOut: t.allowCopyOut,
                                                                      allowPrint: t.allowPrint, approvedOpenIn: t.approvedOpenInBundleIds)))
    }
}
