import Foundation

// ORG02: Outlook search folders over Graph v1.0 `mailSearchFolder`
// ([Learn](https://learn.microsoft.com/graph/api/mailsearchfolder-post?view=graph-rest-1.0)).
//  * Parent: the well-known `searchfolders` (SearchFoldersView); it is outside msgfolderroot, so the folder tree
//    never lists these and their messages are never cached under the search folder's id.
//  * Exchange / OWA system search folders share that parent; `SearchFolderVisibility` drops them as Outlook does.
//  * UNVERIFIED on a tenant: the childFolders list returning `filterQuery` / `sourceFolderIds` (the create response
//    does); PATCH with the `@odata.type` annotation; `GET /mailFolders/{searchFolderId}/messages` returning the
//    items' real `parentFolderId` (the page code falls back to the search folder id, which the app never stores).

struct GMSearchFolder: Decodable {
    var id: String; var displayName: String?; var filterQuery: String?; var sourceFolderIds: [String]?
    var includeNestedFolders: Bool?; var unreadItemCount: Int?; var totalItemCount: Int?
    var isHidden: Bool?; var odataType: String?
    enum CodingKeys: String, CodingKey {
        case id, displayName, filterQuery, sourceFolderIds, includeNestedFolders, unreadItemCount, totalItemCount, isHidden
        case odataType = "@odata.type"
    }
    /// Outlook's rule: system / hidden search folders under SearchFoldersView aren't listed (`SearchFolderVisibility`).
    var isUserFolder: Bool { SearchFolderVisibility.isUserFolder(displayName: displayName, isHidden: isHidden, odataType: odataType) }
    func model(_ mailbox: String) -> SearchFolderSpec {
        SearchFolderSpec(id: id, displayName: displayName ?? "", sourceFolderIds: sourceFolderIds ?? [],
                         includeNestedFolders: includeNestedFolders ?? true, filterQuery: filterQuery ?? "", mailbox: mailbox,
                         unreadCount: unreadItemCount ?? 0, totalCount: totalItemCount ?? 0)
    }
}

extension GraphMailService: MailSearchFolderService {
    public func searchFolders(mailbox: String) async throws -> [SearchFolderSpec] {
        var out: [SearchFolderSpec] = []
        var next: URL? = url("\(p(mailbox))/mailFolders/searchfolders/childFolders", ["$top": "100"])
        while let u = next {
            let page: GMPage<GMSearchFolder> = try await get(u, mailbox: mailbox)
            out += page.value.filter(\.isUserFolder).map { $0.model(mailbox) }
            next = page.nextLink.flatMap(URL.init(string:))
        }
        return out
    }

    public func saveSearchFolder(_ spec: SearchFolderSpec) async throws -> SearchFolderSpec {
        guard let name = FolderTree.cleanName(spec.displayName) else { throw MailFolderError.invalidName }
        var s = spec; s.displayName = name
        let g: GMSearchFolder
        if let id = spec.id {
            g = try await send(url("\(p(spec.mailbox))/mailFolders/\(id)"), method: "PATCH", mailbox: spec.mailbox, json: s.json)
        } else {
            g = try await send(url("\(p(spec.mailbox))/mailFolders/searchfolders/childFolders"), method: "POST", mailbox: spec.mailbox, json: s.json)
        }
        return g.model(spec.mailbox)
    }

    public func deleteSearchFolder(id: String, mailbox: String) async throws {
        let _: GMEmpty = try await send(url("\(p(mailbox))/mailFolders/\(id)"), method: "DELETE", mailbox: mailbox, json: nil)
    }

    public func searchFolderMessages(id: String, mailbox: String, top: Int) async throws -> [MailMessage] {
        try await page(folder: MailFolder(id: id, displayName: "", mailbox: mailbox), before: nil, top: top)
    }
}

/// Fixtures: search folders live in memory and evaluate their criteria over the fixture Inbox.
public final class FixtureSearchFolders: MailSearchFolderService, @unchecked Sendable {
    let base: FixtureMailService
    private let lock = NSLock()
    private var folders: [String: (SearchFolderSpec, SearchFolderCriteria)] = [:]
    public init(base: FixtureMailService) { self.base = base }

    public func searchFolders(mailbox: String) async throws -> [SearchFolderSpec] {
        lock.withLock { folders.values.map(\.0).filter { $0.mailbox == mailbox }.sorted { $0.displayName < $1.displayName } }
    }
    public func saveSearchFolder(_ spec: SearchFolderSpec) async throws -> SearchFolderSpec {
        guard let name = FolderTree.cleanName(spec.displayName) else { throw MailFolderError.invalidName }
        var s = spec; s.displayName = name
        if s.id == nil { s.id = "fixture-sf-" + UUID().uuidString }
        let crit = SearchFolderCriteriaParser.parse(s.filterQuery) ?? SearchFolderCriteria()
        lock.withLock { folders[s.id!] = (s, crit) }
        return s
    }
    public func deleteSearchFolder(id: String, mailbox: String) async throws {
        guard lock.withLock({ folders.removeValue(forKey: id) }) != nil else { throw MailServiceError.notFound }
    }
    public func searchFolderMessages(id: String, mailbox: String, top: Int) async throws -> [MailMessage] {
        guard let crit = lock.withLock({ folders[id]?.1 }) else { throw MailServiceError.notFound }
        let fs = try await base.folders(mailbox: mailbox)
        var out: [MailMessage] = []
        for f in fs where f.wellKnown == .inbox { out += try await base.page(folder: f, before: nil, top: 500) }
        return Array(out.filter(crit.matches).prefix(top))
    }
}

/// Reads back what `SearchFolderCriteria.filterQuery` writes (so the editor can show a saved folder's criteria).
/// Anything else → nil (shown as an advanced filter, edited as text).
public enum SearchFolderCriteriaParser {
    public static func parse(_ q: String) -> SearchFolderCriteria? {
        var c = SearchFolderCriteria()
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        // Split on " and " outside quotes.
        var parts: [String] = [], cur = "", inQ = false
        let chars = Array(t)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "'" { inQ.toggle() }
            if !inQ, String(chars[i...].prefix(5)) == " and " { parts.append(cur); cur = ""; i += 5; continue }
            cur.append(ch); i += 1
        }
        parts.append(cur)
        func unlit(_ s: String) -> String? {
            let x = s.trimmingCharacters(in: .whitespaces)
            guard x.hasPrefix("'"), x.hasSuffix("'"), x.count >= 2 else { return nil }
            return String(x.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        for p in parts.map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if p.hasPrefix("contains(subject, "), p.hasSuffix(")"), let v = unlit(String(p.dropFirst(18).dropLast())) { c.subjectContains = v }
            else if p.hasPrefix("from/emailAddress/address eq "), let v = unlit(String(p.dropFirst(29))) { c.fromAddress = v }
            else if p == "isRead eq false" { c.unreadOnly = true }
            else if p == "flag/flagStatus eq 'flagged'" { c.flaggedOnly = true }
            else if p == "hasAttachments eq true" { c.hasAttachments = true }
            else if p == "importance eq 'high'" { c.importantOnly = true }
            else { return nil }
        }
        return c
    }
}
