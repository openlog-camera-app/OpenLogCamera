"""OpenLog V1 reference implementation (float64). Swift/Metal mirror these constants."""
import numpy as np
A = 0.17883277
B_ = 1 - 4 * A
C_ = 0.5 - A * np.log(4 * A)

def hlg_decode(s):
    """HLG signal [0,1] -> scene linear E [0,1] (BT.2100 inverse OETF, no OOTF)."""
    s = np.asarray(s, float)
    return np.where(s <= 0.5, s * s / 3.0, (np.exp((np.minimum(s, 1.5) - C_) / A) + B_) / 12.0)

def hlg_encode(e):
    e = np.asarray(e, float)
    ec = np.maximum(e, 0)
    return np.where(ec <= 1 / 12, np.sqrt(3 * ec), A * np.log(np.maximum(12 * ec - B_, 1e-300)) + C_)

E_DIFFUSE = float(hlg_decode(0.75))
L_MAX = 1.0 / E_DIFFUSE
L_MIN = -0.005
MID_GRAY = 0.18

OL_B = 0.02
OL_Y0 = 0.01
OL_Y1 = 0.99
OL_K = (OL_Y1 - OL_Y0) / np.log2((L_MAX + OL_B) / OL_B)
OL_SLOPE0 = OL_K / (OL_B * np.log(2))

def sanitize(L):
    L = np.asarray(L, float)
    L = np.where(np.isnan(L), 0.0, L)
    return np.clip(L, L_MIN, L_MAX)

def forward(L):
    """scene-linear L (1.0 = HLG reference white) -> OpenLog V1 normalized signal [0,1]."""
    L = sanitize(L)
    pos = OL_Y0 + OL_K * np.log2((np.maximum(L, 0) + OL_B) / OL_B)
    neg = OL_Y0 + OL_SLOPE0 * L
    return np.clip(np.where(L >= 0, pos, neg), 0.0, 1.0)

def inverse(s):
    s = np.asarray(s, float)
    s = np.where(np.isnan(s), OL_Y0, np.clip(s, 0, 1))
    pos = OL_B * (np.exp2((s - OL_Y0) / OL_K) - 1)
    neg = (s - OL_Y0) / OL_SLOPE0
    return np.where(s >= OL_Y0, pos, neg)

def q10_video(s):
    return np.clip(np.rint(64 + np.asarray(s, float) * 876), 4, 1019)

def dq10_video(code):
    return (np.asarray(code, float) - 64) / 876

M2020_TO_709 = np.array([[1.6605, -0.5876, -0.0728], [-0.1246, 1.1329, -0.0083], [-0.0182, -0.1006, 1.1187]])
M709_TO_2020 = np.linalg.inv(M2020_TO_709)
KR, KB = 0.2627, 0.0593
KG = 1 - KR - KB
def ycbcr_to_rgb_2020(y, cb, cr):
    r = y + 2 * (1 - KR) * cr
    b = y + 2 * (1 - KB) * cb
    g = (y - KR * r - KB * b) / KG
    return r, g, b
def rgb_to_ycbcr_2020(r, g, b):
    y = KR * r + KG * g + KB * b
    return y, (b - y) / (2 * (1 - KB)), (r - y) / (2 * (1 - KR))

def rec709_oetf(x):
    x = np.maximum(x, 0)
    return np.where(x < 0.018, 4.5 * x, 1.099 * np.power(x, 0.45) - 0.099)
