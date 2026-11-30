import Foundation
import MailProbeKit

// Real-tenant READ-ONLY mail probe (docs/RELEASING.md "Mail read probe"). Checks the Graph query shapes the app
// relies on against the signed-in user's own mailbox: GET only, plus POST /v1.0/me/getMailTips (a read-only query).
// The allow-list lives in MailProbeKit/ProbeClient.swift; every request goes through it.
// Prints PASS / FAIL / SKIP / AUTH, HTTP status and Graph error code, counts and schema key names. Never message
// content, addresses, ids or Graph error messages.
//
//   swift run MailReadProbe --self-check                 stub only, no token, no network
//   CC_TOKEN_FILE=/path/token swift run MailReadProbe    real tenant (token from scripts/devtoken.py --mail-read)

let args = CommandLine.arguments
if args.contains("--self-check") {
    let results = await ProbeSelfCheck.run()
    for (ok, msg) in results { print(ok ? "  ✓ \(msg)" : "  ✗ \(msg)") }
    let bad = results.filter { !$0.0 }.count
    print(bad == 0 ? "\nSELF-CHECK PASSED" : "\n\(bad) SELF-CHECK(S) FAILED")
    exit(bad == 0 ? 0 : 1)
}

let tokenPath = ProcessInfo.processInfo.environment["CC_TOKEN_FILE"] ?? ""
guard !tokenPath.isEmpty,
      let token = try? String(contentsOfFile: tokenPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
      !token.isEmpty
else { print("set CC_TOKEN_FILE to a file holding a Graph access token (scripts/devtoken.py --mail-read), or pass --self-check"); exit(2) }

print("MailReadProbe: read-only checks against /me (GET + POST getMailTips only)\n")
let outcomes = await MailReadProbe(client: ProbeClient(token: token, network: URLSessionProbeNetwork())).run()
for line in MailReadProbe.render(outcomes) { print(line) }
exit(outcomes.contains { $0.verdict == .fail || $0.verdict == .auth } ? 1 : 0)
