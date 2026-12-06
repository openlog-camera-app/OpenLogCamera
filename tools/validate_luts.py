import glob, os, sys, json
import numpy as np
from luts_core import *

def parse_cube(path):
    n = None; rows = []; dmin = [0, 0, 0]; dmax = [1, 1, 1]
    for ln in open(path):
        ln = ln.strip()
        if not ln or ln.startswith("#") or ln.startswith("TITLE"): continue
        t = ln.split()
        if t[0] == "LUT_3D_SIZE": n = int(t[1])
        elif t[0] == "DOMAIN_MIN": dmin = [float(x) for x in t[1:4]]
        elif t[0] == "DOMAIN_MAX": dmax = [float(x) for x in t[1:4]]
        else:
            assert len(t) == 3, "bad row"; rows.append([float(x) for x in t])
    arr = np.array(rows); assert n and arr.shape == (n ** 3, 3), "wrong entry count"
    assert np.all(np.isfinite(arr)), "non-finite"
    return n, arr.reshape(n, n, n, 3), dmin, dmax

def trilinear(lut, rgb):
    n = lut.shape[0]; p = np.clip(rgb, 0, 1) * (n - 1)
    i0 = np.minimum(np.floor(p).astype(int), n - 2); f = p - i0
    out = 0
    for dr in (0, 1):
        for dg in (0, 1):
            for db in (0, 1):
                w = (f[:, 0] if dr else 1 - f[:, 0]) * (f[:, 1] if dg else 1 - f[:, 1]) * (f[:, 2] if db else 1 - f[:, 2])
                out = out + w[:, None] * lut[i0[:, 2] + db, i0[:, 1] + dg, i0[:, 0] + dr]
    return out

rng = np.random.default_rng(7)
# test points: random + neutral ramp + realistic range (signals reachable from HLG 10-bit source)
pts = rng.random((200000, 3)); reach = forward(hlg_decode(0.10 + 0.9 * rng.random((200000, 3))) / E_DIFFUSE); ramp = np.linspace(0, 1, 4001)[:, None].repeat(3, 1)
res = {}; ok = True
for name, (fn, _) in LUTS.items():
    p = f"../Resources/LUTs/{name}.cube"
    n, lut, dmin, dmax = parse_cube(p)
    assert dmin == [0, 0, 0] and dmax == [1, 1, 1]
    # sample points with all channels in the reachable signal range [0.0, forward(Lmax)]
    for label, P in (("random", pts), ("reachable_HLGsrc", reach), ("neutral_ramp", ramp)):
        ref = fn(P); got = trilinear(lut, P)
        scale = 876.0 if name.endswith("Linear_Rec2020_Technical") is False else 1.0
        err = np.abs(ref - got)
        e10 = err * 1023 if not name.endswith("Linear_Rec2020_Technical") else err
        res[f"{name}/{label}"] = {"size": n, "max_err": float(e10.max()), "mean_err": float(e10.mean()), "unit": "10-bit codes" if not name.endswith("Linear_Rec2020_Technical") else "linear L"}
        print(f"{name:42s} N={n} {label:16s} max={e10.max():9.3f} mean={e10.mean():8.4f} {res[f'{name}/{label}']['unit']}")
    # exact grid points must reproduce function
    a = np.linspace(0, 1, n); R, G, B = np.meshgrid(a, a, a, indexing="ij")
    g = np.stack([R, G, B], -1).reshape(-1, 3); ge = np.abs(fn(g) - lut[np.round(B*(n-1)).astype(int), np.round(G*(n-1)).astype(int), np.round(R*(n-1)).astype(int)].reshape(-1, 3))
    # ^ file order check: lut[b][g][r] at grid points equals fn(rgb)
    ge = np.abs(fn(g) - lut[np.round(B*(n-1)).astype(int), np.round(G*(n-1)).astype(int), np.round(R*(n-1)).astype(int)].reshape(-1, 3))
    assert ge.max() < 1e-5, f"grid mismatch {ge.max()}"
    # monotone neutral axis for technical LUTs
    ax = np.array([lut[i, i, i, 1] for i in range(n)])
    assert np.all(np.diff(ax) >= -1e-9), "neutral axis not monotone"
    # neutrals stay neutral
    d = np.max(np.abs(lut[np.arange(n), np.arange(n), np.arange(n)] - lut[np.arange(n), np.arange(n), np.arange(n)][:, :1]))
    res[f"{name}/neutral_channel_spread_on_axis"] = float(d); print(f"{name:42s} neutral spread on diagonal: {d:.3g}")
# Reference points (analytic): mid-gray and white through technical LUTs
mg = forward(0.18) * np.ones((1, 3)); wh = forward(1.0) * np.ones((1, 3))
n, lut, _, _ = parse_cube("../Resources/LUTs/OpenLogV1_to_Rec709_Technical.cube")
print("Rec709 LUT: mid gray ->", trilinear(lut, mg)[0, 0], "(expect", float(rec709_oetf(0.18)), ") white ->", trilinear(lut, wh)[0, 0])
# HLG LUT round trip: HLG 10-bit gray ramp -> OpenLog -> LUT -> HLG
n, lut, _, _ = parse_cube("../Resources/LUTs/OpenLogV1_to_HLG_BT2020_Technical.cube")
codes = np.arange(64, 941); hs = dq10_video(codes); ol = dq10_video(q10_video(forward(hlg_decode(hs) / E_DIFFUSE)))
back = trilinear(lut, np.stack([ol] * 3, 1))[:, 0]
rt = np.abs(back - hs) * 876
res["HLG_LUT_roundtrip_gray_ramp_max_err_codes_(10bit video)"] = float(rt.max()); res["HLG_LUT_roundtrip_p99"] = float(np.percentile(rt, 99))
print("HLG round trip via OpenLog 10-bit + LUT: max err (10-bit codes)", rt.max(), "p99", np.percentile(rt, 99))
GATES = {"OpenLogV1_to_Rec709_Technical/reachable_HLGsrc": ("mean_err", 1.0), "OpenLogV1_to_Rec709_Technical/neutral_ramp": ("max_err", 5.0),
         "GothamTealNoir_Creative/reachable_HLGsrc": ("mean_err", 1.0), "OpenLogV1_to_HLG_BT2020_Technical/reachable_HLGsrc": ("mean_err", 1.0),
         "OpenLogV1_to_Linear_Rec2020_Technical/neutral_ramp": ("max_err", 0.01)}
bad = [k for k, (m, th) in GATES.items() if res[k][m] > th]
for k, (m, th) in GATES.items(): print("GATE", "PASS" if res[k][m] <= th else "FAIL", k, m, round(res[k][m], 4), "<=", th)
json.dump(res, open("../Docs/validation_luts_results.json", "w"), indent=1)
print("LUT VALIDATION", "FAILED" if bad else "PASSED"); sys.exit(1 if bad else 0)
