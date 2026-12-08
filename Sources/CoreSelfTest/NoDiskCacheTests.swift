import Foundation
import MailCore
import MailProbeKit

/// 0.3 security review: Graph responses were written to the shared URLCache on disk. NoDiskCache.install must
/// leave no disk cache behind, delete only the URL-cache files, and the shared session must not keep a response.
@MainActor func noDiskCacheTests() {
    print("\nNo disk URL cache (0.3 security review)")
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("nodiskcache-\(UUID().uuidString)", isDirectory: true)
    let app = tmp.appendingPathComponent("test.bundle", isDirectory: true)
    try? fm.createDirectory(at: app.appendingPathComponent("fsCachedData"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: app.appendingPathComponent("com.apple.e5rt.e5bundlecache"), withIntermediateDirectories: true)
    for f in ["Cache.db", "Cache.db-wal", "Cache.db-shm"] { fm.createFile(atPath: app.appendingPathComponent(f).path, contents: Data("x".utf8)) }

    NoDiskCache.install(cachesDirectory: tmp, bundleId: "test.bundle")

    let left = (try? fm.contentsOfDirectory(atPath: app.path)) ?? []
    check(left == ["com.apple.e5rt.e5bundlecache"], "install deletes Cache.db, WAL, SHM and fsCachedData, keeps other caches (left: \(left))")
    check(URLCache.shared.diskCapacity == 0 && URLCache.shared.memoryCapacity == 0, "URLCache.shared holds nothing")
    check((URLSession.shared.configuration.urlCache?.diskCapacity ?? 0) == 0, "URLSession.shared has no disk cache after install")

    let req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/messages/x")!)
    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=3600"])!
    let body = Data(#"{"subject":"s"}"#.utf8)
    URLCache.shared.storeCachedResponse(CachedURLResponse(response: resp, data: body), for: req)
    URLSession.shared.configuration.urlCache?.storeCachedResponse(CachedURLResponse(response: resp, data: body), for: req)
    check(URLCache.shared.cachedResponse(for: req) == nil && URLSession.shared.configuration.urlCache?.cachedResponse(for: req) == nil,
          "a cacheable Graph response is not kept by the shared cache or the shared session")
    check(URLSessionProbeNetwork.session.configuration.urlCache == nil, "MailReadProbe's session has no URL cache")
    try? fm.removeItem(at: tmp)
}
