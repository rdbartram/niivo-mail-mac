import SwiftUI
import TrustCore

/// Replaces the whole window content (not an overlay, so sheets can't show through) while the app is locked,
/// posture-blocked or wiped. State lives in models, so sheets re-present on unlock.
struct TrustGateView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    /// Preview only: render the locked state without locking.
    var previewState: AppLockState? = nil

    var body: some View {
        if skin.brand { NiivoGate(previewState: previewState) } else { classic }
    }

    private var classic: some View {
        let t = app.trust
        return ZStack {
            LinearGradient(colors: [.indigo.opacity(0.18), .pink.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(.background)
            VStack(spacing: 16) {
                if case .wiped(let n) = t.wipe { wiped(n) }
                else if !t.isLocked, let s = t.sessionLock { sessionLocked(s) }
                else if t.isBlocked { blocked() }
                else { locked() }
            }
            .padding(40).frame(maxWidth: 520)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func locked() -> some View {
        let t = app.trust
        Image(systemName: "lock.fill").font(.system(size: 52, weight: .thin)).foregroundStyle(.secondary)
        Text(L("niivo mail is locked")).font(.title.weight(.semibold))
        Text(Self.reason(previewState ?? t.lockState)).foregroundStyle(.secondary)
        Button { Task { await t.unlock() } } label: { Label(L("Unlock with Touch ID"), systemImage: "touchid") }
            .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
        if t.unlockFailed { Text(L("Not unlocked. Try again or use your Mac password.")).font(.caption).foregroundStyle(.red) }
    }

    @ViewBuilder private func blocked() -> some View {
        let t = app.trust
        Image(systemName: "exclamationmark.shield.fill").font(.system(size: 52, weight: .thin)).foregroundStyle(.red)
        Text(L("This Mac doesn't meet your organisation's requirements")).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
        VStack(alignment: .leading, spacing: 4) { ForEach(t.postureReasons, id: \.self) { Text("• " + $0) } }
        Button(L("Check Again")) { Task { await t.checkPosture() } }.disabled(t.postureChecking)
    }

    @ViewBuilder private func wiped(_ n: TrustModel.WipeNotice) -> some View {
        let t = app.trust
        Image(systemName: "trash.slash.fill").font(.system(size: 52, weight: .thin)).foregroundStyle(.red)
        Text(Self.wipeHeadline(n)).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
        Text(TrustModel.wipeReasonText(n.reason, policy: t.policy)).multilineTextAlignment(.center)
        Text(A11yPrefs.shared.regional.dateTime(n.at)).foregroundStyle(.secondary)
        Text(Self.wipeDetail(n)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if n.simulated {
            Text(L("Simulation: only the in-memory fixture stores were wiped.")).font(.caption).foregroundStyle(.orange)
            Button(L("Reset Demo")) { Task { await app.resetWipeSimulation() } }.buttonStyle(.borderedProminent)
        } else {
            HStack {
                Button(L("Sign In Again")) { Task { await app.continueAfterWipe(with: nil) } }.buttonStyle(.borderedProminent)
                if let id = n.nextAccountId {
                    Button(L("Continue with %@", n.nextAccountTitle ?? L("another account"))) { Task { await app.continueAfterWipe(with: id) } }
                }
            }
        }
    }

    @ViewBuilder private func sessionLocked(_ code: String) -> some View {
        let t = app.trust
        Image(systemName: "person.badge.key.fill").font(.system(size: 52, weight: .thin)).foregroundStyle(.secondary)
        Text(L("Sign in again to continue")).font(.title.weight(.semibold))
        Text(TrustModel.sessionLockText(code, policy: t.policy)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        HStack {
            Button(L("Sign In Again")) { Task { await app.signInAgainForSession() } }.buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            Button(L("Try Again")) { Task { await app.enforcementTick() } }
        }
        if let e = AppLifecycle.shared.reauthError { Text(e).font(.caption).foregroundStyle(.red) }
    }

    static func wipeHeadline(_ n: TrustModel.WipeNotice) -> String {
        n.account.map { L("Your organisation removed %@'s data from this Mac", $0) } ?? L("Your organisation removed its data from this Mac")
    }

    static func wipeDetail(_ n: TrustModel.WipeNotice) -> String {
        n.nextAccountId == nil
            ? L("This account's mail and calendar caches, keys and sign-in were deleted. Sign in again once your access is restored.")
            : L("This account's mail and calendar caches, keys and sign-in were deleted. Your other accounts on this Mac were not touched.")
    }

    static func reason(_ s: AppLockState) -> String {
        guard case .locked(let r) = s else { return "" }
        switch r {
        case .launch: return L("Unlock to show mail and calendar.")
        case .idle: return L("Locked after a period of inactivity.")
        case .sleep: return L("Locked when the Mac slept.")
        case .policyChanged: return L("Your organisation's policy changed.")
        case .manual: return L("Locked.")
        }
    }
}

/// The niivo lock screen: paper (carbon in Dark Mode), words in a left column, the wordmark with its blinking cursor
/// (the one cyan element), and the ıı drawn large off the bottom-right edge. Same states and actions as the classic gate.
struct NiivoGate: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var previewState: AppLockState?

    var body: some View {
        let t = app.trust
        GeometryReader { g in
            let inset = max(48, g.size.width * 0.067)
            ZStack(alignment: .topLeading) {
                skin.ground
                // The drawing: the outline ıı, bleeding off the right and bottom edges. Decorative only.
                NiivoMark()
                    .stroke(skin.hair2, lineWidth: 1.5)
                    .frame(width: g.size.height * 0.95 * 238 / 236, height: g.size.height * 0.95)
                    .position(x: g.size.width - g.size.height * 0.30, y: g.size.height * 0.72)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        MonoLabel("niivo mail", bracket: true, wide: true)
                        Spacer()
                        MonoLabel(t.policy.profile == .byod ? L("Personal Mac (BYOD) policy") : L("Managed Mac policy"), wide: true)
                    }
                    Spacer(minLength: 24)
                    content(t)
                        .frame(maxWidth: 560, alignment: .leading)
                    Spacer(minLength: 24)
                    HStack(alignment: .firstTextBaseline) {
                        MonoLabel("niivo.ai", color: skin.ink, wide: true)
                        Spacer()
                        MonoLabel(stateLabel(t), color: isAlarm(t) ? skin.danger : skin.muted, bracket: true)
                    }
                }
                .padding(.horizontal, inset).padding(.vertical, 32)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func isAlarm(_ t: TrustModel) -> Bool { t.isWiped || t.isBlocked }
    private func stateLabel(_ t: TrustModel) -> String {
        if t.isWiped { return L("02 — Wiped") }
        if !t.isLocked, t.sessionLock != nil { return L("04 — Sign in again") }
        if t.isBlocked { return L("03 — Blocked") }
        return L("01 — Locked")
    }

    @ViewBuilder private func content(_ t: TrustModel) -> some View {
        if case .wiped(let n) = t.wipe {
            VStack(alignment: .leading, spacing: 18) {
                MonoLabel(L("Data removed"), color: skin.danger, bracket: true)
                headline(TrustGateView.wipeHeadline(n) + ".")
                Text(TrustModel.wipeReasonText(n.reason, policy: t.policy)).font(skin.sans(15)).foregroundStyle(skin.ink)
                Text(A11yPrefs.shared.regional.dateTime(n.at)).font(skin.sans(15)).foregroundStyle(skin.muted)
                Text(TrustGateView.wipeDetail(n)).font(skin.sans(15)).foregroundStyle(skin.muted)
                if n.simulated {
                    MonoLabel(L("Simulation: only the in-memory fixture stores were wiped."), color: .orange)
                    Button(L("Reset Demo")) { Task { await app.resetWipeSimulation() } }.nvButton(skin, .primary, large: true)
                } else {
                    HStack(spacing: 14) {
                        Button(L("Sign In Again")) { Task { await app.continueAfterWipe(with: nil) } }.nvButton(skin, .primary, large: true)
                        if let id = n.nextAccountId {
                            Button(L("Continue with %@", n.nextAccountTitle ?? L("another account"))) { Task { await app.continueAfterWipe(with: id) } }
                                .nvButton(skin, .ghost, large: true)
                        }
                    }
                }
            }
        } else if !t.isLocked, let code = t.sessionLock {
            VStack(alignment: .leading, spacing: 18) {
                MonoLabel(L("Sign-in needed"), color: skin.danger, bracket: true)
                headline(L("Sign in again to continue."))
                Text(TrustModel.sessionLockText(code, policy: t.policy)).font(skin.sans(15)).foregroundStyle(skin.muted)
                HStack(spacing: 14) {
                    Button(L("Sign In Again")) { Task { await app.signInAgainForSession() } }.nvButton(skin, .primary, large: true)
                        .keyboardShortcut(.defaultAction)
                    Button(L("Try Again")) { Task { await app.enforcementTick() } }.nvButton(skin, .ghost, large: true)
                }
                if let e = AppLifecycle.shared.reauthError { MonoLabel(e, color: skin.danger) }
            }
        } else if t.isBlocked {
            VStack(alignment: .leading, spacing: 18) {
                MonoLabel(L("Requirements not met"), color: skin.danger, bracket: true)
                headline(L("This Mac doesn't meet your organisation's requirements."))
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(t.postureReasons, id: \.self) { r in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            NiivoCut(height: 11, color: skin.danger)
                            Text(r).font(skin.sans(15)).foregroundStyle(skin.ink)
                        }
                    }
                }
                Button(L("Check Again")) { Task { await t.checkPosture() } }.disabled(t.postureChecking).nvButton(skin, .ghost, large: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                NiivoWordmark(size: 104, color: skin.ink).padding(.bottom, 40)
                headline(L("niivo mail is locked.")).padding(.bottom, 10)
                Text(TrustGateView.reason(previewState ?? t.lockState))
                    .font(skin.sans(16)).foregroundStyle(skin.muted).padding(.bottom, 30)
                HStack(spacing: 14) {
                    Button { Task { await t.unlock() } } label: { Label(L("Unlock with Touch ID"), systemImage: "touchid") }
                        .nvButton(skin, .primary, large: true).keyboardShortcut(.defaultAction)
                    MonoLabel(L("↩ Return"), size: NV.Size.labelSm, wide: true)
                }
                if t.unlockFailed {
                    MonoLabel(L("Not unlocked. Try again or use your Mac password."), color: skin.danger).padding(.top, 14)
                }
            }
        }
    }

    private func headline(_ s: String) -> some View {
        Text(s).font(skin.sans(NV.Size.display)).tracking(skin.titleTrack(NV.Size.display))
            .foregroundStyle(skin.ink).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Posture `.restrict`: the app works with tighter controls; say so once per session.
struct PostureBanner: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin
    var body: some View {
        let t = app.trust
        if t.isBlocked || (t.postureDecision != .allow && !app.postureBannerDismissed) {
            let tone: Color = t.isBlocked ? skin.danger : .orange
            HStack(spacing: 8) {
                if skin.brand {
                    Rectangle().fill(tone).frame(width: 3).padding(.vertical, -5)
                    MonoLabel(t.isBlocked ? L("Blocked") : L("Restricted"), color: tone, weight: .medium)
                } else {
                    Image(systemName: t.isBlocked ? "exclamationmark.octagon.fill" : "exclamationmark.shield").foregroundStyle(tone)
                }
                Text((t.isBlocked ? L("This Mac doesn't meet your organisation's requirements: ") : (skin.brand ? "" : L("Restricted mode: ")))
                     + t.postureReasons.joined(separator: " · ")).lineLimit(1).help(t.postureReasons.joined(separator: "\n"))
                Spacer()
                Button(L("Details")) { app.mail.settingsTab = .trust; app.mail.showSettings = true }.nvButton(skin, .quiet)
                if t.isBlocked { Button(L("Check Again")) { Task { await t.checkPosture() } }.nvButton(skin, .quiet) }
                else { Button { app.postureBannerDismissed = true } label: { NSymbol("xmark", size: 10, label: L("Dismiss")) }.buttonStyle(.borderless).accessibilityLabel(L("Dismiss")) }
            }
            .font(skin.brand ? skin.sans(NV.Size.bodySm) : .caption).padding(.horizontal, 12).padding(.vertical, 5)
            .background(tone.opacity(0.12))
            .hairline(skin)
        }
    }
}
