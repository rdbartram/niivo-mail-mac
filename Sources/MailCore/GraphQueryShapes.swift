import Foundation

/// Read-only view of the Graph query strings the mail client sends, so `MailReadProbe` (Sources/MailReadProbe) checks
/// exactly what the app asks for instead of a retyped copy that could drift. Values only; nothing here sends.
public enum GraphQueryShapes {
    /// Message list / search / delta `$select` (`GraphMailService.select`).
    public static var listSelect: String { GraphMailService.select }
    /// List / search `$expand`: label header + PR_SENSITIVITY (`GraphMailService.expandLabel`).
    public static var expandLabel: String { GraphMailService.expandLabel }
    /// Delta `$expand` variant (label only; delta 400s an `or` in the filter) (`GraphMailService.expandLabelOnly`).
    public static var expandLabelOnly: String { GraphMailService.expandLabelOnly }
    /// Reader's lean cast-qualified eventMessage `$select` (`GraphMailService.inviteLeanSelect`).
    public static var inviteLeanSelect: String { GraphMailService.inviteLeanSelect }
    /// `$select` inside `$expand=microsoft.graph.eventMessage/event(...)` (`GraphMailService.inviteEventSelect`).
    public static var inviteEventSelect: String { GraphMailService.inviteEventSelect }
    /// Lean reader `$expand` exactly as `readerInfo` builds it.
    public static var inviteLeanExpand: String { "microsoft.graph.eventMessage/event($select=\(inviteEventSelect))" }
    /// Documented fallback (`meetingInvite`): cast `$expand` only.
    public static let inviteDocumentedExpand = "microsoft.graph.eventMessage/event"
    /// Reader fallback headers GET (`readerInfo`).
    public static let headersSelect = "internetMessageHeaders,isReadReceiptRequested"
    /// Regional settings (`GraphMailService` regional read).
    public static let regionalSelect = "timeZone,workingHours,dateFormat,timeFormat,language"
    /// Automatic replies read.
    public static let automaticRepliesSelect = "automaticRepliesSetting"
    /// Mail folder `$select` (`GraphMailService.folderSelect`).
    public static var folderSelect: String { GraphMailService.folderSelect }
    /// Beta mentions filter (`GraphMailService.mentionedMessageIds`).
    public static let mentionsFilter = "mentionsPreview/isMentioned eq true"
}
