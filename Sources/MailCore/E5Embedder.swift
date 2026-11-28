import Foundation
import CoreML

// E5: multilingual-e5-small (Microsoft Research, MIT licence) on Core ML. One vector space for every language
// (German and English mail on the same matter are comparable, unlike NLEmbedding's per-language spaces).
// Measured on a real 3,852-message mailbox (2026-11-27, body-only thread recovery): MRR 0.57 vs 0.24 for
// NLEmbedding; subject + 255-char preview: 0.46. Built by scripts/build-e5.sh into vendor/e5, bundled by bundle.sh.

/// XLM-RoBERTa SentencePiece-unigram tokenizer (the one multilingual-e5 uses), from `e5-vocab.bin`:
/// u32 count, then per piece f32 score · u16 byte length · UTF-8 bytes; index = token id.
/// Normalisation: NFKC + whitespace collapsed (the model's precompiled charsmap is NFKC-based); Metaspace "▁"
/// prefix and split; Viterbi over piece scores per word; unknown characters → `<unk>` (consecutive ones fused).
public final class E5Tokenizer: @unchecked Sendable {
    public static let bos: Int32 = 0, eos: Int32 = 2, unk: Int32 = 3
    private let ids: [String: Int32]
    private let scores: [Float]
    private let maxPieceScalars: Int
    private let unkScore: Float

    public init?(vocab url: URL) {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count >= 4 else { return nil }
        func u32(_ o: Int) -> UInt32 { d.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: UInt32.self)) } }
        let n = Int(u32(0)); var o = 4
        var ids = [String: Int32](minimumCapacity: n), scores = [Float](repeating: 0, count: n), maxLen = 1, minScore: Float = 0
        for i in 0..<n {
            guard o + 6 <= d.count else { return nil }
            let s = Float(bitPattern: u32(o)), len = Int(d.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: o + 4, as: UInt16.self)) })
            o += 6
            guard o + len <= d.count, let p = String(data: d.subdata(in: o..<(o + len)), encoding: .utf8) else { return nil }
            o += len
            scores[i] = s; minScore = min(minScore, s)
            if i > 3 && ids[p] == nil { ids[p] = Int32(i); maxLen = max(maxLen, p.unicodeScalars.count) }
        }
        self.ids = ids; self.scores = scores; self.maxPieceScalars = maxLen; self.unkScore = minScore - 10
    }

    /// `<s> … </s>`, at most `maxTokens` in total.
    public func encode(_ text: String, maxTokens: Int = 512) -> [Int32] {
        let norm = text.precomposedStringWithCompatibilityMapping
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var out: [Int32] = [Self.bos]
        let budget = maxTokens - 1
        guard !norm.isEmpty else { return out + [Self.eos] }
        // Metaspace: "▁" before every word.
        for word in norm.split(separator: " ") {
            for t in viterbi(Array(("\u{2581}" + word).unicodeScalars)) {
                if out.count >= budget { return out + [Self.eos] }
                out.append(t)
            }
        }
        return out + [Self.eos]
    }

    private func viterbi(_ s: [Unicode.Scalar]) -> [Int32] {
        let n = s.count
        var best = [Float](repeating: -.infinity, count: n + 1), back = [Int](repeating: 0, count: n + 1), tok = [Int32](repeating: Self.unk, count: n + 1)
        best[0] = 0
        for i in 1...n {
            for j in max(0, i - maxPieceScalars)..<i where best[j] > -.infinity {
                var str = String.UnicodeScalarView(); str.append(contentsOf: s[j..<i])
                if let id = ids[String(str)] {
                    let sc = best[j] + scores[Int(id)]
                    if sc > best[i] { best[i] = sc; back[i] = j; tok[i] = id }
                }
            }
            if best[i] == -.infinity, best[i - 1] > -.infinity { best[i] = best[i - 1] + unkScore; back[i] = i - 1; tok[i] = Self.unk }
        }
        var r: [Int32] = [], i = n
        while i > 0 { r.append(tok[i]); i = back[i] }
        r.reverse()
        // Fuse runs of <unk> (as the HF tokenizer does).
        var fused: [Int32] = []
        for t in r where !(t == Self.unk && fused.last == Self.unk) { fused.append(t) }
        return fused
    }
}

/// Document vectors use the "passage: " prefix, queries "query: " (as the model was trained).
public final class E5Embedder: TextEmbedder, @unchecked Sendable {
    public static let space: UInt8 = 10
    public static let dimension = 384
    public var embedderId: String { "e5-small-1" }
    private let model: MLModel
    private let tokenizer: E5Tokenizer
    private let lock = NSLock()
    /// Tokens per document: subject + body excerpt fit comfortably; longer costs time for little gain.
    public var maxTokens = 256

    public init?(modelURL: URL, vocabURL: URL, computeUnits: MLComputeUnits = .all) {
        let cfg = MLModelConfiguration(); cfg.computeUnits = computeUnits
        guard let m = try? MLModel(contentsOf: modelURL, configuration: cfg), let t = E5Tokenizer(vocab: vocabURL) else { return nil }
        model = m; tokenizer = t
    }

    nonisolated(unsafe) private static var sharedModel: E5Embedder??
    private static let sharedLock = NSLock()
    /// NO-BEACHBALL: the bundled model, loaded once per process (CoreML load + compile can take many seconds) and
    /// kept across lock / unlock (weights and vocabulary only, no user data). Never call on the main thread.
    public static func sharedBundled() -> E5Embedder? {
        sharedLock.lock(); defer { sharedLock.unlock() }
        if let m = sharedModel { return m }
        let m = bundled()
        sharedModel = .some(m)
        return m
    }

    /// The copy bundled in the app (Contents/Resources/e5), or `dir` (tests: vendor/e5). nil when not built.
    public static func bundled(in dir: URL? = nil) -> E5Embedder? {
        let base = dir ?? Bundle.main.resourceURL?.appending(path: "e5")
        guard let base else { return nil }
        return E5Embedder(modelURL: base.appending(path: "e5-small.mlmodelc"), vocabURL: base.appending(path: "e5-vocab.bin"))
    }

    public func tokens(_ text: String) -> [Int32] { tokenizer.encode(text, maxTokens: maxTokens) }

    public func vector(_ text: String) -> [Float]? {
        let ids = tokenizer.encode(text, maxTokens: maxTokens)
        let n = max(4, ids.count)
        guard let a = try? MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .int32),
              let m = try? MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .int32) else { return nil }
        for i in 0..<n {
            a[i] = NSNumber(value: i < ids.count ? ids[i] : 1)   // <pad> = 1, masked out
            m[i] = NSNumber(value: i < ids.count ? 1 : 0)
        }
        lock.lock(); defer { lock.unlock() }
        guard let p = try? MLDictionaryFeatureProvider(dictionary: ["input_ids": a, "attention_mask": m]),
              let r = try? model.prediction(from: p), let e = r.featureValue(for: "embedding")?.multiArrayValue else { return nil }
        let p32 = e.dataPointer.bindMemory(to: Float.self, capacity: Self.dimension)
        return Array(UnsafeBufferPointer(start: p32, count: Self.dimension))
    }

    public func embed(_ text: String) -> EmbeddedText? {
        vector("passage: " + text).map { EmbeddedText(space: Self.space, vector: $0) }
    }

    public func embedQuery(_ text: String, spaces: Set<UInt8>) -> [EmbeddedText] {
        guard spaces.contains(Self.space), let v = vector("query: " + text) else { return [] }
        return [EmbeddedText(space: Self.space, vector: v)]
    }

    /// Passage-to-passage comparison (Related): the document form for both sides.
    public func embedPassage(_ text: String) -> EmbeddedText? { embed(text) }
}
