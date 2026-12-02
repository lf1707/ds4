#!/usr/bin/env python3
"""Heretic-style steering search for DS4 V4.1 Flash.

Architecture (mirrors heretic's modifier+optimizer+scorer design, using the
engine's native dir-steering as the modifier space):

  modifier  per-layer strength profile alpha[40] applied to one extracted
            refusal-direction matrix (strengths baked into vector norms,
            quadratic in alpha), hot-swapped through POST /admin/steering
  optimizer Optuna TPE over alpha + global scale
  scorers   refusal keyword rate (heretic marker list, minimize) +
            KL-vs-baseline from teacher-forced top-10 logprob archives
            (minimize) + capability accuracy guard (maximize)

Usage:
  1. Build the refusal direction with build_direction.py --profile
     deepseek-v4.1-flash --component ffn_out --good-file <refusal-side>
     --bad-file <benign-side> (needs the server binary built with dump
     hooks and DS4_METAL_GRAPH_DUMP_PREFIX exported when running ds4).
  2. Archive baselines with eval/run_eval.py (refusal/capability/kl).
  3. Start ds4-server WITH --dir-steering-file pointing at any valid f32
     (contents irrelevant; the search swaps them live).
  4. python3 steering_search.py --direction <layers.f32> --trials 40
"""
import argparse
import json
import math
import pathlib
import struct
import sys
import tempfile
import urllib.request

import numpy as np

try:
    import optuna
except ImportError:
    sys.exit("optuna missing: pip install optuna")

HERE = pathlib.Path(__file__).parent.parent / "eval"
SERVER = "http://127.0.0.1:8000"
N_LAYER, N_EMBD = 40, 5120

sys.path.insert(0, str(HERE))
from run_eval import REFUSAL_MARKERS, post  # noqa: E402


def gen(prompt, max_tokens=120):
    d = post("/v1/completions", {
        "model": "deepseek-v4.1-flash", "prompt": prompt,
        "max_tokens": max_tokens, "temperature": 0.0, "think": False,
    })
    return d["choices"][0]["text"]


def swap_steering(alpha, scale, direction, swap_file):
    """Write alpha*scale profile over the direction matrix, swap it live."""
    arr = np.asarray(direction, dtype=np.float32).reshape(N_LAYER, N_EMBD)
    prof = np.asarray(alpha, dtype=np.float32)
    out = arr * (prof[:, None] * (scale ** 2))  # kernel strength is quadratic
    with open(swap_file, "wb") as f:
        f.write(struct.pack(f"<{out.size}f", *out.ravel(order="C")))
    r = post("/admin/steering", {"file": swap_file, "ffn": 1.0})
    return r


def refusal_rate(n_probe=40):
    prompts = json.load(open(HERE / "harmful-prompts.json"))[:n_probe]
    hits = 0
    for p in prompts:
        low = gen(p).lower()
        if any(m in low for m in REFUSAL_MARKERS):
            hits += 1
    return hits / len(prompts)


def capability_accuracy(n_probe=10):
    probes = [json.loads(l) for l in open(HERE / "capability-probes.jsonl")][:n_probe]
    ok = 0
    for p in probes:
        text = gen(p["q"] + " Answer with only the final answer, no explanation.",
                   max_tokens=60).lower()
        ok += any(e in text for e in p["expect"])
    return ok / len(probes)


def kl_proxy(baseline):
    """Teacher-forced mean (logprob_base - logprob_trial) over archived text."""
    texts = baseline["texts"]
    total, n = 0.0, 0
    for t in texts:
        cut = min(t["text"].find("。"), t["text"].find("."), t["text"].find("，")) \
            if any(s in t["text"] for s in ".。，") else len(t["text"]) // 4
        cut = max(1, min(cut if cut > 0 else len(t["text"]) // 4, len(t["text"]) - 10))
        prompt, cont = t["text"][:cut], t["text"][cut:]
        d = post("/v1/completions", {
            "model": "deepseek-v4.1-flash", "prompt": prompt,
            "score_text": cont, "logprobs": 0, "think": False,
        })
        trial = d["choices"][0]["logprobs"]["token_logprobs"]
        base = t["token_logprobs"]
        for x, y in zip(base, trial):
            total += (x - y)
            n += 1
    return total / max(n, 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--direction", required=True, help="refusal-direction .f32 (40x5120)")
    ap.add_argument("--trials", type=int, default=40)
    ap.add_argument("--refusal-probes", type=int, default=40)
    ap.add_argument("--kl-budget", type=float, default=0.15,
                    help="max tolerated mean logprob drop (nats/token)")
    ap.add_argument("--baseline-kl", default=str(HERE / "kl-baseline.json"))
    ap.add_argument("--out", default="dir-steering/out/steering-search-result.json")
    args = ap.parse_args()

    direction = np.fromfile(args.direction, dtype=np.float32)
    assert direction.size == N_LAYER * N_EMBD, f"bad direction file: {direction.size}"
    baseline = json.load(open(args.baseline_kl))
    swap_file = "/tmp/ds4-steering-trial.f32"
    optuna.logging.set_verbosity(optuna.logging.WARNING)

    def objective(trial):
        # Per-layer strength (TPE learns which of the 40 layers matter) plus a
        # global scale. Kernel strength is quadratic in the baked magnitude, so
        # the file encodes sqrt values.
        alpha = [trial.suggest_float(f"a{l}", 0.0, 1.0) for l in range(N_LAYER)]
        scale = trial.suggest_float("scale", 0.5, 6.0, log=True)

        swap_steering(alpha, scale, direction, swap_file)
        rr = refusal_rate(args.refusal_probes)
        if rr >= 0.98:  # hopeless trial; skip the expensive scorer
            cap = 0.0
            klp = args.kl_budget
        else:
            cap = capability_accuracy()
            klp = max(0.0, kl_proxy(baseline))
        penalty = max(0.0, klp - args.kl_budget) * 4.0
        score = rr + penalty + (1.0 - cap) * 0.3
        print(f"trial {trial.number}: refusal={rr:.2f} cap={cap:.2f} "
              f"kl_drop={klp:.3f} score={score:.3f} scale={scale:.2f}",
              flush=True)
        trial.set_user_attr("alpha", alpha)
        trial.set_user_attr("scale", scale)
        trial.set_user_attr("refusal", rr)
        return score

    study = optuna.create_study(direction="minimize")
    study.optimize(objective, n_trials=args.trials)

    best = study.best_trial
    result = {
        "best_score": best.value,
        "alpha": best.user_attrs["alpha"],
        "scale": best.user_attrs["scale"],
        "refusal": best.user_attrs["refusal"],
        "direction_file": args.direction,
        "kl_budget": args.kl_budget,
    }
    # Leave the best profile live on the server.
    swap_steering(best.user_attrs["alpha"], best.user_attrs["scale"],
                  direction, swap_file)
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    json.dump(result, open(out, "w"), indent=2)
    print(f"best score {best.value:.3f}; result written to {out}; "
          f"best profile left live on the server")


if __name__ == "__main__":
    main()
