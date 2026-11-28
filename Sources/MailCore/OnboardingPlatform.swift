import Foundation

// PLATFORM02-HOOK: pure parts of the onboarding steps for shared / delegated mailboxes, the offline window and
// notification permission (views: CompliantCalendar/OnboardingPlatformViews.swift). Nothing here touches the store,
// the network or UNUserNotificationCenter.

// MARK: - Offline window (never above the trust policy)

public enum OfflineWindowOnboarding {
    /// `window` capped at `maxDays` (same rule as MailModel.window(_:cappedAt:)).
    public static func clamp(_ w: CacheWindow, maxDays: Int, now: Date = .now, calendar: Calendar = .current) -> CacheWindow {
        guard let lim = calendar.date(byAdding: .day, value: -maxDays, to: now) else { return w }
        guard let c = w.cutoff(now: now, calendar: calendar) else { return .days(maxDays) }
        return c < lim ? .days(maxDays) : w
    }

    /// The presets the policy admits, in preset order.
    public static func options(maxDays: Int, now: Date = .now, calendar: Calendar = .current) -> [CacheWindow] {
        CacheWindow.presets.filter { clamp($0, maxDays: maxDays, now: now, calendar: calendar) == $0 }
    }

    public static func title(_ w: CacheWindow) -> String {
        switch w {
        case .days(let d): "\(d) days"
        case .years(let y): y == 1 ? "1 year" : "\(y) years"
        case .everything: "Everything"
        }
    }

    /// What stays on this Mac besides headers, under the policy.
    public static func bodiesNote(allowOfflineBodies: Bool, allowOfflineBodiesForLabelled: Bool) -> String {
        if !allowOfflineBodies {
            return "Your organisation's policy keeps message bodies off this Mac: only headers are kept, bodies load when you open a message."
        }
        if !allowOfflineBodiesForLabelled {
            return "Bodies of unlabelled mail are kept encrypted for offline reading and search; labelled mail loads from the server."
        }
        return "Message bodies are kept encrypted for offline reading and search, as far as each label allows."
    }
}

// MARK: - Notifications permission

/// macOS notification authorisation as the step sees it (mapped from UNAuthorizationStatus by the app).
public enum NotificationPermission: String, Sendable, Hashable, CaseIterable {
    /// No real bundle (screenshots, `swift run`): system notifications can't be posted.
    case unavailable
    case notDetermined, denied, authorized, provisional
}

public enum NotificationOnboarding {
    public enum Action: Sendable, Hashable { case none, ask, openSystemSettings }

    public struct Status: Sendable, Hashable {
        public var text: String
        public var action: Action
    }

    public static func status(_ p: NotificationPermission, enabledInNiivo: Bool) -> Status {
        switch p {
        case .unavailable:
            return Status(text: "This build can't post system notifications (it needs the signed app).", action: .none)
        case .notDetermined:
            return Status(text: enabledInNiivo ? "macOS will ask you to allow notifications." : "Turn notifications on to let macOS ask you.",
                          action: enabledInNiivo ? .ask : .none)
        case .denied:
            return Status(text: "Notifications for niivo mail are off in System Settings.", action: .openSystemSettings)
        case .authorized, .provisional:
            return Status(text: enabledInNiivo ? "Notifications are on. Focus decides when they show and make a sound."
                                               : "macOS allows notifications; turn them on here to get new-mail alerts.",
                          action: .none)
        }
    }

    /// System Settings → Notifications.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
}

// MARK: - Shared / delegated mailboxes

public enum MailboxOnboarding {
    /// The extra mailboxes already open (everything but your own), in sidebar order.
    public static func extra(_ mailboxes: [String]) -> [String] { mailboxes.filter { $0 != "me" } }

    public static func summary(_ mailboxes: [String]) -> String {
        let n = extra(mailboxes).count
        return n == 0 ? "Only your own mailbox is open." : "\(n) shared or delegated mailbox\(n == 1 ? "" : "es") open."
    }
}
