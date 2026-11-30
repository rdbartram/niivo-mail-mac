import Foundation

// COMPOSE02: expand a distribution list / Microsoft 365 group among the recipients into its members.
//
// Graph v1.0, from the API reference as remembered (not re-fetched for this change; UNVERIFIED against a tenant,
// including whether `$filter=mail eq` on /groups works without ConsistencyLevel: eventual):
//  * `GET /groups?$filter=mail eq '{address}'&$select=id,displayName,mail` — the token carries only an address.
//    Distribution lists and mail-enabled security groups are groups in Graph too. Same token as GroupManageService
//    (GroupMember.Read.All in our read set).
//  * `GET /groups/{id}/members?$select=id,displayName,mail&$top=100`, following `@odata.nextLink` up to the cap.
//    Members can be users, contacts, devices or nested groups (`@odata.type`).
// Fails closed: anything that would silently shrink the audience (lookup miss, error, more members than the cap,
// members without an address) keeps the group token and says why; nested groups become group tokens, not dropped.

public struct ExpandedRecipient: Sendable, Hashable {
    public var address: EmailAddress
    public var isGroup: Bool
    public init(address: EmailAddress, isGroup: Bool = false) { self.address = address; self.isGroup = isGroup }
}

public struct GroupExpansionPage: Sendable, Hashable {
    public var members: [ExpandedRecipient]
    /// Members with no mail address (devices, users without a mailbox).
    public var withoutAddress: Int
    /// More members exist than were fetched.
    public var truncated: Bool
    public init(members: [ExpandedRecipient], withoutAddress: Int = 0, truncated: Bool = false) {
        self.members = members; self.withoutAddress = withoutAddress; self.truncated = truncated
    }
}

public protocol GroupExpansionService: Sendable {
    /// The group's directory id for a mail address, nil when no group has it.
    func groupId(forMail address: String) async throws -> String?
    /// Up to `limit` members (one more is fetched to detect truncation).
    func expandMembers(groupId: String, limit: Int) async throws -> GroupExpansionPage
}

public enum GroupExpansion {
    /// Above this the user confirms first.
    public static let confirmAbove = 25
    /// Never more than this many tokens from one group (the rest of the list would be invisible on the token row).
    public static let hardCap = 500

    public enum Outcome: Sendable, Hashable {
        /// Replace the group token with these (already de-duplicated against the draft).
        case replace([ExpandedRecipient])
        /// Ask first ("Expand All Staff into 120 recipients?").
        case confirm(count: Int, [ExpandedRecipient])
        /// Keep the group; the message says why.
        case keep(String)
    }

    public static func plan(group: EmailAddress, page: GroupExpansionPage, existing: [EmailAddress],
                            confirmed: Bool = false) -> Outcome {
        let gname = group.name.isEmpty ? group.address : group.name
        if page.truncated { return .keep("\(gname) has more than \(hardCap) members — kept as a group.") }
        if page.withoutAddress > 0 {
            return .keep("\(gname) has \(page.withoutAddress) member\(page.withoutAddress == 1 ? "" : "s") without an email address — kept as a group so nobody is left out.")
        }
        var seen = Set(existing.map { $0.address.lowercased() })
        seen.insert(group.address.lowercased())
        var out: [ExpandedRecipient] = []
        for m in page.members {
            let k = m.address.address.lowercased()
            guard !k.isEmpty, seen.insert(k).inserted else { continue }
            out.append(m)
        }
        if page.members.isEmpty { return .keep("\(gname) has no members you can see — kept as a group.") }
        if out.count > confirmAbove, !confirmed { return .confirm(count: out.count, out) }
        return .replace(out)
    }

    /// The token list with `group` replaced, in place, by `members`.
    public static func replacing(_ group: EmailAddress, with members: [EmailAddress], in list: [EmailAddress]) -> [EmailAddress] {
        guard let i = list.firstIndex(where: { $0.address.lowercased() == group.address.lowercased() }) else { return list }
        var l = list
        l.replaceSubrange(i...i, with: members)
        return l
    }

    /// OData string literal: `'` doubled.
    public static func odataLiteral(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
}

struct GXGroup: Decodable { var id: String; var mail: String? }
struct GXMember: Decodable {
    var id: String; var displayName: String?; var mail: String?; var type: String?
    enum CodingKeys: String, CodingKey { case id, displayName, mail, type = "@odata.type" }
}

extension GraphGroupsService: GroupExpansionService {
    public func groupId(forMail address: String) async throws -> String? {
        let a = address.trimmingCharacters(in: .whitespaces)
        guard RecipientRanker.looksLikeAddress(a) else { return nil }
        let page: GHPage<GXGroup> = try await read.get(read.url("groups", [
            "$filter": "mail eq \(GroupExpansion.odataLiteral(a))", "$select": "id,mail", "$top": "2",
        ]))
        return page.value.first { $0.mail?.lowercased() == a.lowercased() }?.id ?? page.value.first?.id
    }

    public func expandMembers(groupId: String, limit: Int) async throws -> GroupExpansionPage {
        var url: URL? = read.url("groups/\(groupId)/members", ["$select": "id,displayName,mail", "$top": "100"])
        var members: [ExpandedRecipient] = [], noAddress = 0, seen = 0
        while let u = url {
            let page: GHPage<GXMember> = try await read.get(u)
            for m in page.value {
                seen += 1
                if seen > limit { return GroupExpansionPage(members: members, withoutAddress: noAddress, truncated: true) }
                guard let mail = m.mail, !mail.isEmpty else { noAddress += 1; continue }
                members.append(ExpandedRecipient(address: EmailAddress(name: m.displayName ?? "", address: mail),
                                                 isGroup: m.type?.lowercased().hasSuffix(".group") == true))
            }
            // Only follow Graph's own next link (same host), never an arbitrary URL from the body.
            url = page.nextLink.flatMap(URL.init(string:)).flatMap { $0.host == u.host && $0.scheme == "https" ? $0 : nil }
        }
        return GroupExpansionPage(members: members, withoutAddress: noAddress)
    }
}

extension FixtureGroupsService: GroupExpansionService {
    public func groupId(forMail address: String) async throws -> String? {
        address.lowercased().hasPrefix("all-staff@") || address.lowercased().hasPrefix("team@") ? "g-" + address.lowercased() : nil
    }
    public func expandMembers(groupId: String, limit: Int) async throws -> GroupExpansionPage {
        if groupId.hasPrefix("g-all-staff@") {
            let all = (1...120).map { ExpandedRecipient(address: EmailAddress(name: "Person \($0)", address: "person\($0)@contoso.example")) }
            return GroupExpansionPage(members: Array(all.prefix(limit)), truncated: all.count > limit)
        }
        return GroupExpansionPage(members: [
            ExpandedRecipient(address: EmailAddress(name: "Alex Example", address: "alex@contoso.example")),
            ExpandedRecipient(address: EmailAddress(name: "Sam Sample", address: "sam@contoso.example")),
        ])
    }
}
