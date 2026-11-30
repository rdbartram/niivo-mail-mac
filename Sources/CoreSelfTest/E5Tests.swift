import Foundation
import MailCore

/// E5 parity: the Swift tokenizer must reproduce the Hugging Face token ids, and the bundled Core ML model the
/// PyTorch vectors (vendor/e5/e5-parity.json, written by scripts/build-e5.sh). Skipped when the model isn't built.
@MainActor
func runE5Tests() {
    section("E5 on-device embeddings: tokenizer + Core ML parity")
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: "vendor/e5")
    guard let data = try? Data(contentsOf: dir.appending(path: "e5-parity.json")),
          let fx = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        print("  (skipped: vendor/e5 not built — run scripts/build-e5.sh)"); return
    }
    guard let emb = E5Embedder.bundled(in: dir) else { check(false, "E5 model loads from vendor/e5"); return }
    emb.maxTokens = 512
    var minCos: Float = 1
    for f in fx {
        guard let text = f["text"] as? String, let ids = (f["ids"] as? [NSNumber])?.map({ $0.int32Value }),
              let ref = (f["vec"] as? [NSNumber])?.map({ $0.floatValue }) else { continue }
        let got = emb.tokens(text)
        check(got == ids, "E5 tokens match HF for \(text.prefix(40))… (got \(got.prefix(12))…, want \(ids.prefix(12))…)")
        guard let v = emb.vector(text) else { check(false, "E5 vector for \(text.prefix(30))"); continue }
        minCos = min(minCos, zip(v, ref).reduce(0) { $0 + $1.0 * $1.1 })
    }
    check(minCos > 0.995, "E5 Core ML vectors match PyTorch (min cosine \(minCos))")
    // Cross-language: a German and an English mail about the same matter are closer than an unrelated one.
    if let de = emb.embed("Die Veeam Lizenz für den Backup-Server läuft nächste Woche ab."),
       let en = emb.embed("Our Veeam backup licence expires next week, please renew."),
       let other = emb.embed("Training am Donnerstag fällt wegen Regen aus.") {
        let d = { (a: [Float], b: [Float]) in zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        check(d(de.vector, en.vector) > d(de.vector, other.vector) + 0.02, "E5: same matter across DE/EN beats unrelated")
    }
    let t0 = Date()
    for i in 0..<20 { _ = emb.embed("Offerte \(i): Ersatz Server, 3 Tage Arbeit, Lieferung bis Ende Monat. Freundliche Grüsse") }
    print(String(format: "  E5 embed: %.1f ms/message", Date().timeIntervalSince(t0) * 50))
}
