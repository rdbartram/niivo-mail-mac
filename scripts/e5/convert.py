# Convert intfloat/multilingual-e5-small (Microsoft Research, MIT licence) to Core ML for niivo mail.
#   (input_ids, attention_mask) [1, L] int32, L in 4...512  ->  embedding [1, 384] (mean-pooled over the mask, L2-normalised)
# Weights 8-bit linear (≈114 MB); compute FLOAT32 (FLOAT16 compute produced NaN in the attention mask).
# Also writes the tokenizer vocabulary as a compact binary for the Swift tokenizer (E5Tokenizer) and a parity
# fixture (texts → token ids → embedding) the self-test compares against.
#   usage: convert.py <outdir>
import json, os, struct, sys, numpy as np, torch, coremltools as ct
from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights
from transformers import AutoModel, AutoTokenizer

NAME, REV = "intfloat/multilingual-e5-small", "614241f622f53c4eeff9890bdc4f31cfecc418b3"
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
tok = AutoTokenizer.from_pretrained(NAME, revision=REV)
base = AutoModel.from_pretrained(NAME, revision=REV, torch_dtype=torch.float32, attn_implementation="eager").eval()

class Wrap(torch.nn.Module):
    def __init__(self, m): super().__init__(); self.m = m
    def forward(self, ids, mask):
        h = self.m(input_ids=ids, attention_mask=mask).last_hidden_state
        w = mask.unsqueeze(-1).to(h.dtype)
        return torch.nn.functional.normalize((h * w).sum(1) / w.sum(1).clamp(min=1), dim=-1)

w = Wrap(base).eval()
ex = tok(["passage: Hallo, anbei die Offerte für das Projekt."], return_tensors="pt", padding="max_length", max_length=128)
traced = torch.jit.trace(w, (ex["input_ids"].to(torch.int32), ex["attention_mask"].to(torch.int32)), strict=False)
L = ct.RangeDim(lower_bound=4, upper_bound=512, default=128)
ml = ct.convert(traced, inputs=[ct.TensorType("input_ids", shape=(1, L), dtype=np.int32),
                                ct.TensorType("attention_mask", shape=(1, L), dtype=np.int32)],
                outputs=[ct.TensorType("embedding", dtype=np.float32)],
                minimum_deployment_target=ct.target.macOS15, compute_precision=ct.precision.FLOAT32, convert_to="mlprogram")
ml = linear_quantize_weights(ml, OptimizationConfig(global_config=OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=2048)))
ml.short_description = "multilingual-e5-small (Microsoft Research, MIT) sentence embedding, mean-pooled, L2-normalised, 384-d"
ml.save(os.path.join(out, "e5-small.mlpackage"))

# Vocabulary: u32 count, then per piece: f32 score, u16 byte length, UTF-8 bytes. Index = token id.
tj = json.loads(tok.backend_tokenizer.to_str())
vocab = tj["model"]["vocab"]
with open(os.path.join(out, "e5-vocab.bin"), "wb") as f:
    f.write(struct.pack("<I", len(vocab)))
    for piece, score in vocab:
        b = piece.encode("utf-8"); f.write(struct.pack("<fH", score, len(b))); f.write(b)

# Parity fixture: the Swift tokenizer must give these ids; the Core ML model these vectors.
texts = ["passage: Could you confirm our VCSP licence capacity is within 120% of reported consumption?",
         "passage: Thomas kann sich nicht bei easylearn einloggen, der Kontoprüfcode funktioniert nicht.",
         "query: Lizenz Problem   mit  Grüßen", "passage: Merci pour votre message, nous revenons vers vous demain.",
         "passage: Offerte Nr. 2026-0417 – Ersatz Server (ﬁnal), 3½ Tage à CHF 1'800.–",
         "passage: Grazie per la risposta! 😀 Ci vediamo lunedì alle 09:30."]
fx = []
for t in texts:
    e = tok([t], return_tensors="pt", truncation=True, max_length=512)
    fx.append({"text": t, "ids": e["input_ids"][0].tolist(),
               "vec": [round(x, 6) for x in w(e["input_ids"], e["attention_mask"]).detach().numpy()[0].tolist()]})
json.dump(fx, open(os.path.join(out, "e5-parity.json"), "w"))
print("wrote", out)
