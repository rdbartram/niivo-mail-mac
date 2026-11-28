import Foundation

// PLATFORM02-HOOK: local, content-free crash / diagnostics log. Nothing is uploaded.
// * `DiagnosticsLog`: plaintext JSON lines (kind + whitelisted identifier fields only) in a 0700 directory, files 0600,
//   rotated by size (`diagnostics.log`, `.1` … `.{keep-1}`), so the total stays ≤ keep × maxBytes.
// * `DiagnosticsDigest`: reduces MetricKit JSON (`MXDiagnosticPayload` / `MXMetricPayload.jsonRepresentation()`) to a
//   whitelist of numeric / version fields and the top frames as binary+offset. Termination reasons, exception
//   reasons, VM region info, paths and anything not whitelisted are dropped.
// * `CrashBreadcrumb`: an uncaught-exception handler (exception NAME only, never the reason) and fatal-signal handlers
//   that `write(2)` a preformatted line to a pre-opened fd (async-signal-safe), then restore the previous disposition
//   and re-raise so the system crash report still happens. The breadcrumb is folded into the log on the next launch.

public final class DiagnosticsLog: @unchecked Sendable {
    public let dir: URL
    public let maxBytes: Int
    public let keep: Int
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    public static let fileName = "diagnostics.log"
    public static let breadcrumbName = "crash-breadcrumb.log"

    public init(dir: URL, maxBytes: Int = 128 * 1024, keep: Int = 3, now: @escaping @Sendable () -> Date = { Date() }) {
        self.dir = dir; self.maxBytes = max(1024, maxBytes); self.keep = max(1, keep); self.now = now
    }

    public var current: URL { dir.appending(path: Self.fileName) }
    public var breadcrumbURL: URL { dir.appending(path: Self.breadcrumbName) }
    func rotated(_ i: Int) -> URL { i == 0 ? current : dir.appending(path: "\(Self.fileName).\(i)") }

    /// Oldest first.
    public var files: [URL] {
        (0..<keep).reversed().map(rotated).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func ensureDir() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    static func createPrivate(_ u: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: u.path) { fm.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
    }

    /// One line. Field values are reduced to identifier tokens (`DiagnosticsDigest.clean`); others become "redacted".
    public func record(_ kind: String, _ fields: [String: String] = [:]) {
        var o: [String: String] = fields.reduce(into: [:]) { $0[DiagnosticsDigest.cleanKey($1.key)] = DiagnosticsDigest.clean($1.value) }
        o["kind"] = DiagnosticsDigest.cleanKey(kind)
        o["t"] = "\(Int(now().timeIntervalSince1970))"
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        lock.withLock {
            do {
                try ensureDir()
                Self.createPrivate(current)
                let size = (try? FileManager.default.attributesOfItem(atPath: current.path)[.size] as? Int) ?? 0
                if size + d.count + 1 > maxBytes { rotate() }
                let h = try FileHandle(forWritingTo: current)
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: d + Data("\n".utf8))
            } catch {}
        }
    }

    private func rotate() {
        let fm = FileManager.default
        try? fm.removeItem(at: rotated(keep - 1))
        if keep > 1 {
            for i in stride(from: keep - 2, through: 0, by: -1) where fm.fileExists(atPath: rotated(i).path) {
                try? fm.moveItem(at: rotated(i), to: rotated(i + 1))
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rotated(i + 1).path)
            }
        }
        Self.createPrivate(current)
    }

    /// All lines, oldest first (for "Copy diagnostics"). Call off the main thread.
    public func text() -> String {
        lock.withLock { files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined() }
    }

    /// Next launch: fold the crash breadcrumb into the log and empty it. Returns the lines folded.
    @discardableResult
    public func collectBreadcrumb() -> Int {
        guard let raw = try? String(contentsOf: breadcrumbURL, encoding: .utf8), !raw.isEmpty else { return 0 }
        var n = 0
        for line in raw.split(separator: "\n") {
            guard let p = CrashBreadcrumb.parse(String(line)) else { continue }
            record(p.kind, p.fields); n += 1
        }
        try? Data().write(to: breadcrumbURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: breadcrumbURL.path)
        return n
    }
}

// MARK: - MetricKit digest (whitelist)

public enum DiagnosticsDigest {
    /// Keys copied from `diagnosticMetaData` (and metric payloads). Everything else is dropped.
    public static let metaKeys: Set<String> = [
        "appVersion", "appBuildVersion", "osVersion", "platformArchitecture", "regionFormat",
        "exceptionType", "exceptionCode", "signal", "hangDuration", "totalCPUTime", "totalSampledTime", "writesCaused",
        "launchDuration",
    ]
    public static let metricKeys: Set<String> = [
        "peakMemoryUsage", "cumulativeCPUTime", "cumulativeForegroundTime", "cumulativeBackgroundTime",
        "cumulativeNormalAppExitCount", "cumulativeAbnormalExitCount", "cumulativeAppWatchdogExitCount",
        "cumulativeMemoryResourceLimitExitCount", "cumulativeBadAccessExitCount", "cumulativeIllegalInstructionExitCount",
        "cumulativeLogicalWrites", "appVersion", "appBuildVersion", "osVersion",
    ]
    static let kinds: [(json: String, kind: String)] = [
        ("crashDiagnostics", "crash"), ("hangDiagnostics", "hang"), ("cpuExceptionDiagnostics", "cpuException"),
        ("diskWriteExceptionDiagnostics", "diskWriteException"), ("appLaunchDiagnostics", "launch"),
    ]
    public static let maxFrames = 8

    /// Identifier token or "redacted": letters, digits and `._:,=+-`, ≤ 64. Whitespace (prose, subjects), `/`
    /// (paths), `@` (addresses) and any other punctuation → "redacted".
    public static func clean(_ v: String) -> String {
        let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:,=+-")
        guard !s.isEmpty, s.count <= 64, s.allSatisfy({ ok.contains($0) }) else { return "redacted" }
        return s
    }
    /// For whitelisted version-like values and binary names only ("macOS 15.2 (24C101)", "3.5 sec", "niivo mail"):
    /// spaces → `_`, parentheses dropped, then `clean`.
    public static func normalise(_ v: String) -> String {
        var s = v.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "_")
        s.removeAll { $0 == "(" || $0 == ")" }
        return clean(s)
    }
    static func cleanKey(_ k: String) -> String {
        let s = clean(k); return s == "redacted" ? "x" : s
    }

    static func scalar(_ v: Any) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    /// `MXDiagnosticPayload.jsonRepresentation()` → one record per diagnostic.
    public static func diagnostics(fromJSON data: Data) -> [(kind: String, fields: [String: String])] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var out: [(String, [String: String])] = []
        for (json, kind) in kinds {
            for d in (o[json] as? [[String: Any]]) ?? [] {
                var f: [String: String] = [:]
                for (k, v) in (d["diagnosticMetaData"] as? [String: Any]) ?? [:] where metaKeys.contains(k) {
                    if let s = scalar(v) { f[k] = normalise(s) }
                }
                if let tree = d["callStackTree"] as? [String: Any] {
                    let fr = frames(tree)
                    if !fr.isEmpty { f["frames"] = fr.joined(separator: ",") }
                }
                out.append((kind, f))
            }
        }
        return out
    }

    /// `MXMetricPayload.jsonRepresentation()` → one record of whitelisted leaves (first occurrence of each key).
    public static func metrics(fromJSON data: Data) -> [String: String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        var f: [String: String] = [:]
        func walk(_ v: Any, depth: Int) {
            guard depth < 8 else { return }
            if let d = v as? [String: Any] {
                for (k, x) in d {
                    if metricKeys.contains(k), f[k] == nil, let s = scalar(x) { f[k] = normalise(s) } else { walk(x, depth: depth + 1) }
                }
            } else if let a = v as? [Any] { for x in a.prefix(50) { walk(x, depth: depth + 1) } }
        }
        walk(o, depth: 0)
        return f
    }

    /// The attributed thread's frames, innermost first, as `binary+offset` (names cleaned; paths dropped).
    static func frames(_ tree: [String: Any]) -> [String] {
        let stacks = (tree["callStacks"] as? [[String: Any]]) ?? []
        guard let stack = stacks.first(where: { ($0["threadAttributed"] as? Bool) == true }) ?? stacks.first,
              var frame = (stack["callStackRootFrames"] as? [[String: Any]])?.first else { return [] }
        var out: [String] = []
        while out.count < maxFrames {
            let name = (frame["binaryName"] as? String).map(normalise) ?? "redacted"
            let off = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.int64Value ?? -1
            out.append("\(name)+\(off)")
            guard let next = (frame["subFrames"] as? [[String: Any]])?.first else { break }
            frame = next
        }
        return out
    }
}

// MARK: - Crash breadcrumb (signals + uncaught exceptions)

nonisolated(unsafe) private var breadcrumbFD: Int32 = -1
nonisolated(unsafe) private var breadcrumbBuf: UnsafeMutablePointer<UInt8>?
nonisolated(unsafe) private var previousActions: UnsafeMutablePointer<sigaction>?
nonisolated(unsafe) private var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
private let breadcrumbBufSize = 96

private func crashSignalHandler(_ sig: Int32, _ info: UnsafeMutablePointer<__siginfo>?, _ ctx: UnsafeMutableRawPointer?) {
    if breadcrumbFD >= 0, let buf = breadcrumbBuf {
        let n = CrashBreadcrumb.format(signal: sig, time: Int(time(nil)), into: buf, capacity: breadcrumbBufSize)
        _ = write(breadcrumbFD, buf, n)
    }
    if let prev = previousActions, sig > 0, sig < 32 {
        sigaction(sig, prev + Int(sig), nil)
    } else {
        signal(sig, SIG_DFL)
    }
    raise(sig)
}

private func crashExceptionHandler(_ e: NSException) {
    if breadcrumbFD >= 0 {
        let line = "exception name=\(DiagnosticsDigest.clean(e.name.rawValue)) t=\(Int(Date().timeIntervalSince1970))\n"
        _ = line.withCString { write(breadcrumbFD, $0, strlen($0)) }
    }
    previousExceptionHandler?(e)
}

public enum CrashBreadcrumb {
    public static let signals: [Int32] = [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP]

    /// "crash signal=<n> t=<epoch>\n" into `buf` without allocating or closures (async-signal-safe). Returns the count.
    public static func format(signal: Int32, time: Int, into buf: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        var i = 0
        putLiteral("crash signal=", buf, &i, capacity)
        putInt(Int(signal), buf, &i, capacity)
        putLiteral(" t=", buf, &i, capacity)
        putInt(time, buf, &i, capacity)
        if i < capacity { buf[i] = 0x0A; i += 1 }
        return i
    }

    static func putLiteral(_ s: StaticString, _ buf: UnsafeMutablePointer<UInt8>, _ i: inout Int, _ cap: Int) {
        let p = s.utf8Start
        var k = 0
        while k < s.utf8CodeUnitCount && i < cap { buf[i] = p[k]; i += 1; k += 1 }
    }

    static func putInt(_ v: Int, _ buf: UnsafeMutablePointer<UInt8>, _ i: inout Int, _ cap: Int) {
        var x = v
        if x < 0 { if i < cap { buf[i] = 0x2D; i += 1 }; x = x == Int.min ? Int.max : -x }
        var len = 1, t = x
        while t >= 10 { t /= 10; len += 1 }
        guard i + len <= cap else { return }
        var k = len - 1
        while k >= 0 { buf[i + k] = UInt8(0x30 + x % 10); x /= 10; k -= 1 }
        i += len
    }

    /// Parses a breadcrumb line back into a log record (unknown lines are dropped).
    public static func parse(_ line: String) -> (kind: String, fields: [String: String])? {
        let parts = line.split(separator: " ").map(String.init)
        guard let head = parts.first, head == "crash" || head == "exception" else { return nil }
        var f: [String: String] = [:]
        for p in parts.dropFirst() {
            let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2, ["signal", "name", "t"].contains(kv[0]) else { continue }
            f[kv[0] == "t" ? "crashedAt" : kv[0]] = DiagnosticsDigest.clean(kv[1])
        }
        guard f["signal"] != nil || f["name"] != nil else { return nil }
        return (head == "crash" ? "crash.signal" : "crash.exception", f)
    }

    /// Installs once per process. Opens the breadcrumb (0600, append) and keeps the fd for the handlers.
    public static func install(log: DiagnosticsLog) {
        guard breadcrumbFD < 0 else { return }
        try? log.ensureDir()
        DiagnosticsLog.createPrivate(log.breadcrumbURL)
        let fd = open(log.breadcrumbURL.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        breadcrumbBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: breadcrumbBufSize)
        let prev = UnsafeMutablePointer<sigaction>.allocate(capacity: 32)
        prev.initialize(repeating: sigaction(), count: 32)
        previousActions = prev
        breadcrumbFD = fd
        for s in signals {
            var a = sigaction()
            a.__sigaction_u.__sa_sigaction = crashSignalHandler
            a.sa_flags = SA_SIGINFO
            sigemptyset(&a.sa_mask)
            sigaction(s, &a, prev + Int(s))
        }
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(crashExceptionHandler)
    }
}
