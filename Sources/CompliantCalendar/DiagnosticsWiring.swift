import SwiftUI
import AppKit
import MetricKit
import TrustCore

// PLATFORM02-HOOK: content-free diagnostics (TrustCore/DiagnosticsLog.swift). Started from
// LifecycleDelegate.applicationWillFinishLaunching, on a background queue (file work never on the main thread).
// MetricKit delivers diagnostic payloads (crashes, hangs, CPU / disk-write exceptions) on a later launch; only the
// whitelisted digest is written. Local only: Settings → "Reveal diagnostics" / "Copy diagnostics"; nothing is sent.

final class AppDiagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = AppDiagnostics()
    let log = DiagnosticsLog(dir: AppConfig.supportDir.appending(path: "Diagnostics", directoryHint: .isDirectory))
    private var started = false
    private let lock = NSLock()

    /// Real bundle only (screenshots / `swift run` / previews skip MetricKit and the handlers).
    static var enabled: Bool {
        Bundle.main.bundleIdentifier != nil && ProcessInfo.processInfo.environment["CC_DEMO_ALLOW_CAPTURE"] != "1"
    }

    func start() {
        guard Self.enabled, lock.withLock({ () -> Bool in if started { return false }; started = true; return true }) else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let folded = log.collectBreadcrumb()   // before install: the handlers append to the same file
            CrashBreadcrumb.install(log: log)
            let info = Bundle.main.infoDictionary ?? [:]
            let v = ProcessInfo.processInfo.operatingSystemVersion
            log.record("launch", ["appVersion": DiagnosticsDigest.normalise(info["CFBundleShortVersionString"] as? String ?? ""),
                                  "appBuildVersion": DiagnosticsDigest.normalise(info["CFBundleVersion"] as? String ?? ""),
                                  "osVersion": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
                                  "previousCrashes": "\(folded)"])
            MXMetricManager.shared.add(self)   // delivered once via didReceive (no re-read of past payloads each launch)
        }
    }

    private func record(_ p: MXDiagnosticPayload) {
        for d in DiagnosticsDigest.diagnostics(fromJSON: p.jsonRepresentation()) { log.record("metrickit." + d.kind, d.fields) }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) { for p in payloads { record(p) } }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads {
            let f = DiagnosticsDigest.metrics(fromJSON: p.jsonRepresentation())
            if !f.isEmpty { log.record("metrickit.metrics", f) }
        }
    }
}

/// Mail Settings → Diagnostics.
struct DiagnosticsSettingsSection: View {
    var body: some View {
        Section(L("Diagnostics")) {
            HStack {
                Button(L("Reveal diagnostics")) {
                    let d = AppDiagnostics.shared.log
                    Task.detached(priority: .userInitiated) {
                        let target = d.files.last ?? d.dir
                        try? FileManager.default.createDirectory(at: d.dir, withIntermediateDirectories: true,
                                                                 attributes: [.posixPermissions: 0o700])
                        await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([target]) }
                    }
                }
                Button(L("Copy diagnostics")) {
                    let d = AppDiagnostics.shared.log
                    Task.detached(priority: .userInitiated) {
                        let text = d.text()
                        await MainActor.run {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text.isEmpty ? L("(no diagnostics recorded)") : text, forType: .string)
                        }
                    }
                }
                Spacer()
            }
            Text(L("A small local log of launches, crashes and hangs (versions, signal and exception type, code offsets). No subjects, addresses, message text or file paths, and nothing is sent anywhere: copy it into a support request yourself if you want to."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
