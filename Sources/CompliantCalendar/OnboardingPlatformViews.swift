import SwiftUI
import AppKit
import UserNotifications
import CalendarCore
import MailCore

// PLATFORM02-HOOK: onboarding steps for shared / delegated mailboxes, the offline window and notification permission.
// Pure parts: MailCore/OnboardingPlatform.swift. No `@State` (CLT): state lives in observable models. Every write goes
// through the existing paths (MailboxManager.add, MailModel.setWindow, the notification settings save), so policy
// caps and validation are the same as in Settings.

@MainActor @Observable
final class OnboardingPlatformState {
    static let shared = OnboardingPlatformState()
    var permission: NotificationPermission = .notDetermined
    var checking = false

    /// Reads the authorisation off the main thread (UNUserNotificationCenter answers asynchronously).
    func refreshPermission() {
        guard MailNotifier.systemEnabled, !ThemePreview.isRunning else { permission = .unavailable; return }
        checking = true
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let p: NotificationPermission
            switch s.authorizationStatus {
            case .authorized: p = .authorized
            case .provisional, .ephemeral: p = .provisional
            case .denied: p = .denied
            default: p = .notDetermined
            }
            Task { @MainActor in OnboardingPlatformState.shared.permission = p; OnboardingPlatformState.shared.checking = false }
        }
    }

    func ask() {
        guard MailNotifier.systemEnabled, !ThemePreview.isRunning else { permission = .unavailable; return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            Task { @MainActor in OnboardingPlatformState.shared.refreshPermission() }
        }
    }
}

// MARK: Mailboxes

struct OnboardingMailboxesStep: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin

    var body: some View {
        let mail = app.mail
        let m = mail.mailboxManager
        @Bindable var b = m
        OnboardingTitle(title: "Shared and delegated mailboxes",
                        lead: "Open a team mailbox or someone's mailbox you have access to. Microsoft 365 can't list them, so add each by address; access is checked first.")
        OnboardingCard(label: "Open now") {
            Text(MailboxOnboarding.summary(mail.mailboxes)).font(skin.sans(NV.Size.body)).foregroundStyle(skin.muted)
            ForEach(MailboxOnboarding.extra(mail.mailboxes), id: \.self) { mb in
                HStack(spacing: 8) { MailboxBadge(mailbox: mb, size: 18); Text(MailboxDisplay.title(mb)).font(skin.sans(NV.Size.body)) }
            }
        }
        OnboardingCard(label: "Add a mailbox") {
            if mail.started && mail.sync != nil {
                NField("name@company.com", text: $b.query, label: "Mailbox", style: .bordered, symbol: "tray.2") {
                    Task { if await m.add() { m.query = "" } }
                }
                Picker("Use as", selection: $b.kind) { ForEach(MailboxAccessKind.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .fixedSize()
                HStack {
                    NButton(m.validating ? "Checking access…" : "Add mailbox", kind: .ghost) { Task { if await m.add() { m.query = "" } } }
                        .disabled(m.validating || m.query.trimmingCharacters(in: .whitespaces).isEmpty)
                    Spacer()
                }
                if let e = m.error { Text(e).font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.danger) }
                Text("Pinned mailboxes sync in the background; change that in Settings → Mail.").font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.muted)
            } else {
                Text("Mail is still starting. You can add mailboxes later from the sidebar (Add mailbox…).")
                    .font(skin.sans(NV.Size.body)).foregroundStyle(skin.muted)
            }
        }
    }
}

// MARK: Offline window

struct OnboardingOfflineStep: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin

    var body: some View {
        let mail = app.mail
        let t = mail.ai.trustPolicy
        let options = OfflineWindowOnboarding.options(maxDays: mail.maxWindowDays)
        OnboardingTitle(title: "What stays on this Mac",
                        lead: "niivo keeps recent mail encrypted on this Mac so it opens instantly and search works offline. Older mail still loads from the server.")
        OnboardingCard(label: "History kept per mailbox") {
            ForEach(mail.mailboxes, id: \.self) { mb in
                HStack {
                    MailboxBadge(mailbox: mb, size: 18)
                    Text(MailboxDisplay.title(mb)).font(skin.sans(NV.Size.body))
                    Spacer()
                    Picker("Keep", selection: Binding(get: { OfflineWindowOnboarding.clamp(mail.settings.window(for: mb), maxDays: mail.maxWindowDays) },
                                                      set: { w in
                                                          let c = OfflineWindowOnboarding.clamp(w, maxDays: mail.maxWindowDays)
                                                          Task { await mail.setWindow(c, for: mb) }
                                                      })) {
                        ForEach(options, id: \.self) { w in Text(OfflineWindowOnboarding.title(w)).tag(w) }
                    }
                    .labelsHidden().fixedSize()
                    .disabled(!mail.started)
                }
            }
            if mail.maxWindowDays < 3650 {
                Text("Your organisation's policy caps history at \(mail.maxWindowDays) days.").font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.muted)
            }
        }
        OnboardingCard(label: "Message bodies") {
            Text(OfflineWindowOnboarding.bodiesNote(allowOfflineBodies: t.allowOfflineBodies,
                                                    allowOfflineBodiesForLabelled: t.allowOfflineBodiesForLabelled))
                .font(skin.sans(NV.Size.body)).foregroundStyle(skin.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Notifications

struct OnboardingNotificationsStep: View {
    @Environment(AppModel.self) private var app
    @Environment(\.skin) private var skin

    var body: some View {
        let mail = app.mail
        let st = OnboardingPlatformState.shared
        let s = MailNotifier.shared.settings(mail)
        let status = NotificationOnboarding.status(st.permission, enabledInNiivo: s.enabled)
        OnboardingTitle(title: "Notifications",
                        lead: "Get a notification for new mail. Labelled, private and encrypted mail only says \u{201C}New confidential message\u{201D}.")
        OnboardingCard(label: "New mail") {
            Toggle("Notify me about new mail in the Inbox", isOn: Binding(get: { s.enabled }, set: { on in
                var n = s; n.enabled = on
                Task {
                    await mail.update { $0.notifications = n }
                    MailNotifier.shared.settingsChanged(n)   // asks macOS for permission when turned on
                    try? await Task.sleep(for: .milliseconds(600))
                    st.refreshPermission()
                }
            }))
            .disabled(!mail.started)
            Text(status.text).font(skin.sans(NV.Size.bodySm)).foregroundStyle(skin.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                switch status.action {
                case .ask: NButton("Allow notifications", kind: .ghost) { st.ask() }
                case .openSystemSettings: NButton("Open Notification settings", kind: .ghost) { NSWorkspace.shared.open(NotificationOnboarding.settingsURL) }
                case .none: EmptyView()
                }
                if st.permission != .unavailable { NButton("Check again", kind: .ghost) { st.refreshPermission() } }
                Spacer()
            }
        }
        .onAppear { st.refreshPermission() }
    }
}
