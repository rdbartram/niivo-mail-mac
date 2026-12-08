import Foundation
import MailProbeKit

/// MailReadProbe's method allow-list + output hygiene, against a stub transport (no network, no token).
@MainActor
func runMailProbeTests() async {
    section("Mail read probe (allow-list, stub)")
    for (ok, msg) in await ProbeSelfCheck.run() { check(ok, msg) }
}
