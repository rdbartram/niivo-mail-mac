#!/usr/bin/env bash
# Build the on-device embedding model for niivo mail (docs/SEARCH-QUALITY.md, "e5"):
#   vendor/e5/e5-small.mlmodelc  compiled Core ML model (multilingual-e5-small, 8-bit weights, ≈114 MB)
#   vendor/e5/e5-vocab.bin       tokenizer vocabulary (250,002 SentencePiece pieces + scores)
#   vendor/e5/e5-parity.json     reference token ids + vectors for the self-test
#   vendor/e5/LICENSE            MIT licence of the model (Microsoft Research)
# vendor/ is git-ignored; bundle.sh copies vendor/e5 into the app when present. Needs uv (Python 3.12) and network
# access to Hugging Face once. No Xcode: the model is compiled with MLModel.compileModel from a Swift script.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=vendor/e5
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"
uv venv -q --python 3.12 "$WORK/venv"
# coremltools 9 is tested with torch 2.7; newer torch/transformers emit ops it can't convert.
uv pip install -q --python "$WORK/venv/bin/python" "torch==2.7.0" "transformers==4.46.3" "coremltools==9.0" "numpy<2.3" sentencepiece
TOKENIZERS_PARALLELISM=false "$WORK/venv/bin/python" scripts/e5/convert.py "$WORK/out"
cat > "$WORK/compile.swift" <<'EOF'
import CoreML
import Foundation
let src = URL(fileURLWithPath: CommandLine.arguments[1]), dst = URL(fileURLWithPath: CommandLine.arguments[2])
let sem = DispatchSemaphore(value: 0)
Task {
    do {
        let c = try await MLModel.compileModel(at: src)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.moveItem(at: c, to: dst)
        print("compiled", dst.lastPathComponent)
    } catch { print("compile failed:", error); exit(1) }
    sem.signal()
}
sem.wait()
EOF
swift "$WORK/compile.swift" "$WORK/out/e5-small.mlpackage" "$OUT/e5-small.mlmodelc"
cp "$WORK/out/e5-vocab.bin" "$WORK/out/e5-parity.json" "$OUT/"
cat > "$OUT/LICENSE" <<'EOF'
multilingual-e5-small — https://huggingface.co/intfloat/multilingual-e5-small
MIT License. Copyright (c) Microsoft Corporation.
Wang, Liang et al. "Multilingual E5 Text Embeddings: A Technical Report", 2024.
Converted to Core ML (8-bit weights) by scripts/build-e5.sh.
EOF
du -sh "$OUT"/*
