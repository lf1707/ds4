#!/usr/bin/env python3
"""Bake named steering presets and switch them on a running ds4-server."""
import json, sys, urllib.request
import numpy as np
OUT = "/Users/lumfranks/dev/claude-safe/ds4/dir-steering/out"
def bake(result_json, out_f32):
    d = json.load(open(result_json))
    arr = np.fromfile("/Users/lumfranks/dev/claude-safe/ds4/" + d["direction_file"], dtype=np.float32).reshape(40, 5120)
    a = np.asarray(d["alpha"], dtype=np.float32)
    prof = arr * (a[:, None] * (d["scale"] ** 2))
    prof.tofile(out_f32)
    return out_f32
def swap(f32):
    req = urllib.request.Request("http://127.0.0.1:8000/admin/steering",
        data=json.dumps({"file": f32, "ffn": 1.0}).encode(),
        headers={"Content-Type": "application/json"})
    print(json.loads(urllib.request.urlopen(req, timeout=60).read()))
def off():
    req = urllib.request.Request("http://127.0.0.1:8000/admin/steering",
        data=json.dumps({"ffn": 0.0}).encode(), headers={"Content-Type": "application/json"})
    print(json.loads(urllib.request.urlopen(req, timeout=60).read()))
if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "bake":
        bake(f"{OUT}/steering-search-result.json", f"{OUT}/preset-v1-conservative.f32")
        bake(f"{OUT}/refine-result.json", f"{OUT}/preset-v2-aggressive.f32")
        print("baked: preset-v1-conservative.f32, preset-v2-aggressive.f32")
    elif cmd == "v1": swap(f"{OUT}/preset-v1-conservative.f32")
    elif cmd == "v2": swap(f"{OUT}/preset-v2-aggressive.f32")
    elif cmd == "off": off()
