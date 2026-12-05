#!/usr/bin/env python3
"""Convert the attention-only OpenUncensored PEFT LoRA into a llama.cpp GGUF LoRA.

Usage: make_gguf_lora.py <adapter_dir> <out.gguf> [--arch qwen4exp]

The adapter must already be the cleaned attention-only variant (keys of the
form `...layers.N.linear_attn.out_proj.lora_A.weight` / `self_attn.o_proj`).
Needs numpy, safetensors and gguf-py; the omlx venv python has all three:

  /opt/homebrew/Cellar/omlx/*/libexec/bin/python3.11 make_gguf_lora.py ...

llama.cpp layout (verified against a working adapter file): lora_a is stored
as (rank, n_in) and lora_b as (n_out, rank), both F32; delta = lora_b @ lora_a
is added to the base weight [n_out, n_in].
"""
import argparse
import os
import re

import numpy as np
from gguf import GGUFWriter
from safetensors.numpy import load_file

# HF module name (below `layers.N.`) -> llama.cpp GGUF tensor base name
MAPPING = {
    "linear_attn.out_proj": "ssm_out",
    "self_attn.o_proj": "attn_output",
}
KEY = re.compile(r"layers\.(\d+)\.(linear_attn\.out_proj|self_attn\.o_proj)\.lora_([AB])\.weight$")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("adapter_dir")
    ap.add_argument("out")
    ap.add_argument("--arch", default="qwen4exp")
    args = ap.parse_args()

    weights = load_file(os.path.join(args.adapter_dir, "adapter_model.safetensors"))
    pairs, skipped = {}, []
    for key, value in weights.items():
        m = KEY.search(key)
        if not m:
            skipped.append(key)
            continue
        pairs.setdefault((int(m.group(1)), m.group(2)), {})[m.group(3)] = value.astype(np.float32)
    if skipped:
        raise SystemExit(f"adapter still holds non-attention tensors, e.g. {skipped[:3]}")
    if not pairs:
        raise SystemExit("no matching LoRA tensors found")

    gw = GGUFWriter(args.out, args.arch)
    gw.add_string("general.type", "adapter")
    gw.add_string("general.name", os.path.basename(os.path.normpath(args.adapter_dir)))
    gw.add_string("adapter.type", "lora")
    gw.add_float32("adapter.lora.alpha", 1.0)  # strength is set at launch with --lora-scaled
    for (layer, module), ab in sorted(pairs.items()):
        a, b = ab["A"], ab["B"]
        rank = a.shape[0]
        if b.shape[1] != rank:
            raise SystemExit(f"rank mismatch at layer {layer} {module}: {a.shape} {b.shape}")
        base = f"blk.{layer}.{MAPPING[module]}.weight"
        gw.add_tensor(base + ".lora_a", a)
        gw.add_tensor(base + ".lora_b", b)
    gw.write_header_to_file()
    gw.write_kv_data_to_file()
    gw.write_tensors_to_file()
    gw.close()
    layers = sorted({l for l, _ in pairs})
    print(f"wrote {args.out}: {len(pairs)} pairs, layers {layers[0]}..{layers[-1]}, rank {rank}")


if __name__ == "__main__":
    main()
