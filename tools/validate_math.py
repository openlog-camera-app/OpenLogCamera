import json, sys
import numpy as np
from openlog import *
res = {}; ok = True
def check(name, val, thr, cmp="<="):
    global ok
    p = (val <= thr) if cmp == "<=" else (val >= thr)
    ok &= bool(p)
    res[name] = {"measured": float(val), "threshold": thr, "cmp": cmp, "pass": bool(p)}
    print(f"{'PASS' if p else 'FAIL'} {name}: {val:.6g} {cmp} {thr}")

Ls = np.concatenate([np.linspace(L_MIN, 0, 2000), np.geomspace(1e-6, L_MAX, 200000)])
s = forward(Ls)
check("roundtrip_max_abs_error_L (float64)", np.max(np.abs(inverse(s) - Ls)[s > 0]), 1e-9)
check("monotonic_min_step_over_domain (>0)", np.min(np.diff(forward(np.linspace(L_MIN, L_MAX, 400001)))), 0.0, ">=")
check("hlg_ref_white_L_at_075 (|L-1|)", abs(float(hlg_decode(0.75)) / E_DIFFUSE - 1), 1e-12)
check("hlg_roundtrip_max_abs (signal)", np.max(np.abs(hlg_encode(hlg_decode(np.linspace(0, 1, 100001))) - np.linspace(0, 1, 100001))), 1e-9)
check("black_L0_signal_err", abs(float(forward(0.0)) - OL_Y0), 1e-12)
check("top_Lmax_signal_err", abs(float(forward(L_MAX)) - OL_Y1), 1e-12)
check("C1_continuity_at_0 (rel slope diff)", abs((float(forward(1e-9)) - float(forward(-1e-9))) / 2e-9 - OL_SLOPE0) / OL_SLOPE0, 1e-3)
res["mid_gray_signal"] = float(forward(MID_GRAY)); res["ref_white_signal"] = float(forward(1.0))
res["stops_covered_above_black_offset"] = float(np.log2((L_MAX + OL_B) / OL_B))
print("mid gray signal", res["mid_gray_signal"], "ref white signal", res["ref_white_signal"])
g = np.linspace(0, 1, 1001); rgb = np.stack([g, g, g]); out = forward(hlg_decode(rgb) / E_DIFFUSE)
check("neutral_gray_max_channel_diff", np.max(np.abs(out[0] - out[1])) + np.max(np.abs(out[1] - out[2])), 0.0)
bad = np.array([np.nan, np.inf, -np.inf, -1e9, 1e9])
fb = forward(bad); fi = inverse(np.array([np.nan, np.inf, -np.inf, 5.0, -5.0]))
check("nan_inf_forward_finite_in_[0,1]", float(np.all(np.isfinite(fb)) and np.all((fb >= 0) & (fb <= 1))), 1.0, ">=")
check("nan_inf_inverse_finite", float(np.all(np.isfinite(fi))), 1.0, ">=")
check("nan_maps_to_black_signal_err", abs(float(fb[0]) - OL_Y0), 1e-12)
codes = np.arange(64, 941); hs = dq10_video(codes)
Lsrc = hlg_decode(hs) / E_DIFFUSE
ocode = q10_video(forward(Lsrc)); Lrt = inverse(dq10_video(ocode))
uniq = len(np.unique(ocode))
res["unique_openlog_codes_for_876_hlg_codes"] = int(uniq)
print("unique OpenLog codes from 876 HLG codes:", uniq)
check("hlg_codes_lost_fraction (info loss vs clean 10-bit HLG ramp)", 1 - uniq / 876, 0.12)
# Implementation check: error must stay within theoretical half-code bound of the OpenLog quantizer
slope = np.where(Lsrc >= 0, OL_K / ((np.maximum(Lsrc, 0) + OL_B) * np.log(2)), OL_SLOPE0)   # d signal / d L
bound_L = 0.5 / 876 / slope * 1.001
check("quantization_err_over_halfcode_bound (max ratio)", float(np.max(np.abs(Lrt - Lsrc) / bound_L)), 1.001)
mask = Lsrc >= 0.002
relerr = np.abs(np.log2(np.maximum(Lrt[mask], 1e-9) / Lsrc[mask]))
res["quantization_max_err_stops_L>=0.002 (info)"] = float(relerr.max())
print("max err stops (L>=0.002):", relerr.max())
check("quantization_max_err_stops_log_region (<= 2x half code: (L+B)/L<=2 for L>=B)", float(np.max(relerr[Lsrc[mask] >= OL_B])), 2*0.5/(876*OL_K)*1.001)
Lh = hlg_decode(dq10_video(np.arange(64, 941)))
step_h = np.diff(np.log2(np.maximum(Lh, 1e-12)))[(Lh[1:] / E_DIFFUSE) >= 0.002]
Lo = inverse(dq10_video(np.arange(64, 941)))
step_o = np.diff(np.log2(np.maximum(Lo, 1e-9)))[Lo[1:] >= 0.002]
res["hlg_step_stops_max_above_0.002"] = float(step_h.max())
res["openlog_step_stops_max_above_0.002"] = float(step_o.max())
print("max code step (stops) HLG:", step_h.max(), "OpenLog:", step_o.max())
rng = np.random.default_rng(1); rgb = rng.random((3, 100000))
y, cb, cr = rgb_to_ycbcr_2020(*rgb)
check("ycbcr_roundtrip_max_err", np.max(np.abs(np.stack(ycbcr_to_rgb_2020(y, cb, cr)) - rgb)), 1e-12)
check("video_range_black_white_err", abs(float(dq10_video(64))) + abs(float(dq10_video(940)) - 1), 1e-12)
cbq = np.rint(512 + cb * 896); cbr = (cbq - 512) / 896
check("chroma_10bit_quant_max_err", np.max(np.abs(cbr - cb)), 0.5 / 896 + 1e-12)
prim = np.array([[1,0,0],[0,1,0],[0,0,1],[1,1,0],[0,1,1],[1,0,1]], float).T
po = forward(hlg_decode(prim) / E_DIFFUSE)
check("saturated_patches_in_range", float(np.all((po >= 0) & (po <= 1))), 1.0, ">=")
wedge = MID_GRAY * 2.0 ** np.arange(-7, 3); wedge = wedge[wedge <= L_MAX]
wr = inverse(dq10_video(q10_video(forward(wedge))))
res["wedge_err_stops_all_patches (info, -7 stop patch sits in the linear toe)"] = np.abs(np.log2(wr / wedge)).tolist()
m2 = wedge >= OL_B
check("wedge_patch_max_err_stops (patches with L>=B)", float(np.max(np.abs(np.log2(wr[m2] / wedge[m2])))), 2*0.5/(876*OL_K)*1.001)
json.dump(res, open("../Docs/validation_math_results.json", "w"), indent=1)
gl = [-0.005, 0.0, 1e-4, 0.01, 0.18, 0.5, 1.0, 2.0, float(L_MAX)]
json.dump({"B": OL_B, "Y0": OL_Y0, "Y1": OL_Y1, "Lmax": float(L_MAX), "K": float(OL_K), "Ediffuse": E_DIFFUSE,
           "vectors": [{"L": l, "s": float(forward(l))} for l in gl],
           "hlg": [{"sig": x, "E": float(hlg_decode(x))} for x in [0, 0.1, 0.5, 0.75, 1.0]]},
          open("../Tests/golden.json", "w"), indent=1)
print("ALL PASS" if ok else "SOME FAILED"); sys.exit(0 if ok else 1)
