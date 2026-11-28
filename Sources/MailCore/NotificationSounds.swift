import Foundation

// PLATFORM02-HOOK: new-mail notification sounds. A sound is only ever a property of the system notification
// (`UNNotificationSound`), so Focus / Do Not Disturb and the per-app notification settings decide whether it plays:
// niivo never plays a sound itself and never raises the interruption level.
// * Choice per folder (Inbox of any mailbox, or an extra notifying folder) and for VIPs, else the default.
// * Locked app and restricted (labelled / private / protected) notifications never use the VIP sound (it would tell a
//   bystander who it is from); the folder's choice still applies, so a silenced folder stays silent. A burst summary
//   is silent when every item's folder is silenced, else the default sound.

public enum MailNotificationSound: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    /// The system's default notification sound.
    case standard
    /// Silent (the banner still shows if Focus allows).
    case none
    // macOS alert sounds (by name; if a name can't be resolved, macOS plays the default sound).
    case glass = "Glass", ping = "Ping", pop = "Pop", purr = "Purr", submarine = "Submarine", tink = "Tink",
         hero = "Hero", funk = "Funk", blow = "Blow", bottle = "Bottle", frog = "Frog", morse = "Morse", sosumi = "Sosumi",
         basso = "Basso"

    public var id: String { rawValue }
    public var title: String {
        switch self { case .standard: "Default"; case .none: "None"; default: rawValue }
    }
    /// The sound file name for `UNNotificationSoundName`, nil for `.standard` / `.none`.
    public var systemName: String? {
        switch self { case .standard, .none: nil; default: rawValue }
    }
}

public enum MailNotificationSounds {
    public enum Context: Sendable, Equatable { case single, restricted, locked, summary }

    /// Which sound a notification gets. `folderId` is the message's folder (Inbox or an extra notifying folder).
    public static func sound(settings s: MailNotificationSettings, folderId: String?, fromVIP: Bool,
                             context: Context) -> MailNotificationSound {
        switch context {
        case .summary: return s.sound
        case .locked, .restricted:
            if let f = folderId, let fs = s.folderSounds[f] { return fs }
            return s.sound
        case .single:
            if fromVIP, let v = s.vipSound { return v }
            if let f = folderId, let fs = s.folderSounds[f] { return fs }
            return s.sound
        }
    }

    /// Burst summary: silent only when every item's folder is silenced.
    public static func summarySound(settings s: MailNotificationSettings, folderIds: [String]) -> MailNotificationSound {
        if !folderIds.isEmpty, folderIds.allSatisfy({ s.folderSounds[$0] == MailNotificationSound.none }) { return .none }
        return s.sound
    }
}
