import Foundation

/// Graph responses (messages, delta pages, directory, groups) must never reach disk in plaintext. Most Graph clients
/// send through `URLSession.shared`, whose `URLCache.shared` writes responses to
/// `~/Library/Caches/<bundle id>/Cache.db` + `fsCachedData/`. Found in the 0.3 pre-release security review: a real
/// install held 279 cached Graph responses there, 70 of them full `me/messages/{id}` bodies.
///
/// `install()` runs first thing in every process that talks to Graph (the app's `AppEntry.main`, OfficeMCP): it
/// replaces the shared cache with one that holds nothing and deletes what an earlier build left behind. Clients that
/// already use their own ephemeral session without a cache (attachments, photos, protected content) are unaffected.
public enum NoDiskCache {
    public static func install(cachesDirectory: URL? = nil, bundleId: String? = Bundle.main.bundleIdentifier) {
        URLCache.shared.removeAllCachedResponses()
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        purge(cachesDirectory: cachesDirectory, bundleId: bundleId)
    }

    /// Deletes the URL-cache files only (Cache.db, its WAL/SHM, fsCachedData); other caches in the folder stay.
    @discardableResult
    public static func purge(cachesDirectory: URL? = nil, bundleId: String?) -> [String] {
        let fm = FileManager.default
        guard let base = cachesDirectory ?? fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return [] }
        let name = bundleId ?? ProcessInfo.processInfo.processName
        guard !name.isEmpty else { return [] }
        let dir = base.appendingPathComponent(name, isDirectory: true)
        var removed: [String] = []
        for f in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"] {
            let u = dir.appendingPathComponent(f)
            if fm.fileExists(atPath: u.path), (try? fm.removeItem(at: u)) != nil { removed.append(f) }
        }
        return removed
    }
}
