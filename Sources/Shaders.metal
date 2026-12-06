#include <metal_stdlib>
using namespace metal;

// ---- OpenLog V1 constants (mirror tools/openlog.py; verified by Tests/golden.json) ----
constant float HLG_A = 0.17883277f;
constant float HLG_B = 0.28466892f;
constant float HLG_C = 0.559910729529562f;
constant float E_DIFFUSE = 0.26496256042100724f;     // scene E of HLG 75% signal
constant float L_MAX = 3.774118118465752f;           // 1 / E_DIFFUSE
constant float L_MIN = -0.005f;
constant float OL_B = 0.02f;
constant float OL_Y0 = 0.01f;
constant float OL_K = 0.12949908935393048f;          // signal per stop
constant float OL_SLOPE0 = OL_K / (OL_B * 0.6931471805599453f);

struct Params {
    uint srcKind;      // 0 = 10-bit HLG BT.2020, 1 = 8-bit SDR BT.709, 2 = 10-bit other (shown as-is)
    uint displayMode;  // 0 flat signal, 1 Rec.709 technical, 2 HLG native, 3 LUT
    uint rot;          // 0..3 quarter turns clockwise
    uint drawW, drawH, srcW, srcH;
    uint zebraOn; float zebraLevel; uint peakOn; uint falseColorOn;
    uint monitorEncoded;   // 1: monitoring tools measure the OpenLog encoded signal, 0: the source signal
};

float hlgDecode(float s) {
    s = clamp(s, 0.0f, 1.0f);
    return s <= 0.5f ? s * s / 3.0f : (exp((s - HLG_C) / HLG_A) + HLG_B) / 12.0f;
}
float hlgEncode(float e) {
    e = max(e, 0.0f);
    return e <= 1.0f / 12.0f ? sqrt(3.0f * e) : HLG_A * log(max(12.0f * e - HLG_B, 1e-30f)) + HLG_C;
}
float openLogFwd(float L) {
    L = isnan(L) ? 0.0f : clamp(L, L_MIN, L_MAX);
    float s = L >= 0.0f ? OL_Y0 + OL_K * log2((L + OL_B) / OL_B) : OL_Y0 + OL_SLOPE0 * L;
    return clamp(s, 0.0f, 1.0f);
}
float3 openLogFwd3(float3 L) { return float3(openLogFwd(L.x), openLogFwd(L.y), openLogFwd(L.z)); }
float openLogInv(float s) {
    s = isnan(s) ? OL_Y0 : clamp(s, 0.0f, 1.0f);
    return s >= OL_Y0 ? OL_B * (exp2((s - OL_Y0) / OL_K) - 1.0f) : (s - OL_Y0) / OL_SLOPE0;
}
float3 openLogInv3(float3 s) { return float3(openLogInv(s.x), openLogInv(s.y), openLogInv(s.z)); }

// BT.2020 non-constant-luminance YCbCr <-> RGB (normalized: Y 0..1, Cb/Cr -0.5..0.5)
constant float KR2020 = 0.2627f, KB2020 = 0.0593f, KG2020 = 0.678f;
float3 ycc2rgb2020(float y, float cb, float cr) {
    float r = y + 2.0f * (1.0f - KR2020) * cr;
    float b = y + 2.0f * (1.0f - KB2020) * cb;
    float g = (y - KR2020 * r - KB2020 * b) / KG2020;
    return float3(r, g, b);
}
float3 rgb2ycc2020(float3 c) {
    float y = KR2020 * c.x + KG2020 * c.y + KB2020 * c.z;
    return float3(y, (c.z - y) / (2.0f * (1.0f - KB2020)), (c.x - y) / (2.0f * (1.0f - KR2020)));
}
float3 ycc2rgb709(float y, float cb, float cr) {
    float r = y + 1.5748f * cr, b = y + 1.8556f * cb;
    float g = (y - 0.2126f * r - 0.0722f * b) / 0.7152f;
    return float3(r, g, b);
}
float3 rec2020to709(float3 c) {
    return float3(1.6605f * c.x - 0.5876f * c.y - 0.0728f * c.z,
                  -0.1246f * c.x + 1.1329f * c.y - 0.0083f * c.z,
                  -0.0182f * c.x - 0.1006f * c.y + 1.1187f * c.z);
}
float oetf709(float x) { x = max(x, 0.0f); return x < 0.018f ? 4.5f * x : 1.099f * pow(x, 0.45f) - 0.099f; }
float3 shoulder(float3 x) { const float k = 0.8f; return select(k + (1.0f - k) * (1.0f - exp(-(x - k) / (1.0f - k))), x, x <= k); }
float3 rec709FromL(float3 L2020) {
    float3 l = rec2020to709(L2020);
    float y = dot(l, float3(0.2126f, 0.7152f, 0.0722f));
    float mn = min(l.x, min(l.y, l.z));
    if (mn < 0.0f) { float t = clamp(y / max(y - mn, 1e-9f), 0.0f, 1.0f); l = max(y + (l - y) * t, 0.0f); }
    l = clamp(shoulder(l), 0.0f, 1.0f);
    return float3(oetf709(l.x), oetf709(l.y), oetf709(l.z));
}

// Decode 16-bit left-justified 10-bit sample (normalized by 65535) to 10-bit code value.
float code10(float v) { return v * 65535.0f / 64.0f; }

float3 sourceHLGSignal(float y16, float2 c16) {
    float Y = clamp((code10(y16) - 64.0f) / 876.0f, -0.07f, 1.09f);
    float cb = (code10(c16.x) - 512.0f) / 896.0f, cr = (code10(c16.y) - 512.0f) / 896.0f;
    return ycc2rgb2020(Y, cb, cr);   // non-linear HLG R'G'B'
}

// ---------------- Recording kernel: HLG 10-bit -> OpenLog V1 10-bit 4:2:0 ----------------
// One thread per 2x2 luma block. Chroma is bilinearly resampled to full resolution at left co-sited
// positions (avoids nearest-neighbour chroma smearing), then re-subsampled using the left column average.
kernel void openlogRecord(texture2d<float, access::sample> inY [[texture(0)]],
                          texture2d<float, access::sample> inC [[texture(1)]],
                          texture2d<float, access::write> outY [[texture(2)]],
                          texture2d<float, access::write> outC [[texture(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler sm(coord::pixel, filter::linear, address::clamp_to_edge);
    uint W = inY.get_width(), H = inY.get_height();
    uint x0 = gid.x * 2, y0 = gid.y * 2;
    if (x0 >= W || y0 >= H) return;
    float2 cbcrAcc = float2(0);
    for (uint j = 0; j < 2; j++) {
        for (uint i = 0; i < 2; i++) {
            uint x = x0 + i, y = y0 + j;
            float yv = inY.read(uint2(x, y)).x;
            // chroma texel i sits at luma x = 2i (left co-sited): texel-centre coord = x/2 + 0.5, y: (y+0.5)/2 - 0.5 + 0.5
            float2 cc = inC.sample(sm, float2(float(x) * 0.5f + 0.5f, (float(y) + 0.5f) * 0.5f)).xy;
            float3 hlg = sourceHLGSignal(yv, cc);
            float3 L = float3(hlgDecode(hlg.x), hlgDecode(hlg.y), hlgDecode(hlg.z)) / E_DIFFUSE;
            float3 ol = openLogFwd3(L);
            float3 ycc = rgb2ycc2020(ol);
            float yc = clamp(round(64.0f + ycc.x * 876.0f), 4.0f, 1019.0f);
            outY.write(float4(yc * 64.0f / 65535.0f, 0, 0, 1), uint2(x, y));
            if (i == 0) cbcrAcc += ycc.yz;
        }
    }
    float2 cc = cbcrAcc * 0.5f;
    float cbc = clamp(round(512.0f + cc.x * 896.0f), 4.0f, 1019.0f);
    float crc = clamp(round(512.0f + cc.y * 896.0f), 4.0f, 1019.0f);
    outC.write(float4(cbc * 64.0f / 65535.0f, crc * 64.0f / 65535.0f, 0, 1), gid);
}

// ---------------- Preview / monitoring kernel ----------------
float2 srcCoord(uint2 p, constant Params &P, thread bool &inside) {
    float dw = float(P.drawW), dh = float(P.drawH);
    bool swap = (P.rot & 1) == 1;
    float sw = swap ? float(P.srcH) : float(P.srcW), sh = swap ? float(P.srcW) : float(P.srcH);
    float scale = min(dw / sw, dh / sh);
    float2 c = (float2(p) + 0.5f - float2(dw, dh) * 0.5f) / scale;    // centred, in rotated-source pixels
    inside = fabs(c.x) <= sw * 0.5f && fabs(c.y) <= sh * 0.5f;
    float2 q;
    switch (P.rot) {   // inverse-rotate to sensor orientation
        case 0: q = c; break;
        case 1: q = float2(c.y, -c.x); break;
        case 2: q = -c; break;
        default: q = float2(-c.y, c.x); break;
    }
    return q + float2(P.srcW, P.srcH) * 0.5f;
}

float3 falseColor(float s) {
    if (s < 0.05f) return float3(0.35f, 0.0f, 0.55f);
    if (s < 0.15f) return float3(0.0f, 0.15f, 0.8f);
    if (s < 0.38f) return float3(0.0f, 0.55f, 0.55f);
    if (s < 0.50f) return float3(0.35f, 0.35f, 0.35f);
    if (s < 0.62f) return float3(0.1f, 0.7f, 0.1f);
    if (s < 0.80f) return float3(0.75f, 0.75f, 0.75f);
    if (s < 0.92f) return float3(0.95f, 0.85f, 0.1f);
    if (s < 0.98f) return float3(0.95f, 0.4f, 0.0f);
    return float3(1.0f, 0.0f, 0.0f);
}

kernel void previewKernel(texture2d<float, access::sample> inY [[texture(0)]],
                          texture2d<float, access::sample> inC [[texture(1)]],
                          texture3d<float, access::sample> lut [[texture(2)]],
                          texture2d<float, access::write> outT [[texture(3)]],
                          constant Params &P [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= P.drawW || gid.y >= P.drawH) return;
    constexpr sampler sm(coord::pixel, filter::linear, address::clamp_to_edge);
    constexpr sampler lsm(coord::normalized, filter::linear, address::clamp_to_edge);
    bool inside;
    float2 sp = srcCoord(gid, P, inside);
    if (!inside) { outT.write(float4(0.02f, 0.02f, 0.02f, 1), gid); return; }
    float yv = inY.sample(sm, sp).x;
    float2 cc = inC.sample(sm, float2(sp.x * 0.5f + 0.25f, sp.y * 0.5f)).xy;
    float3 sig;     // source non-linear RGB
    if (P.srcKind == 1) {
        float Y = (yv * 255.0f - 16.0f) / 219.0f; float cb = (cc.x * 255.0f - 128.0f) / 224.0f, cr = (cc.y * 255.0f - 128.0f) / 224.0f;
        sig = ycc2rgb709(Y, cb, cr);
    } else { sig = sourceHLGSignal(yv, cc); }
    sig = clamp(sig, 0.0f, 1.0f);
    float3 L = float3(hlgDecode(sig.x), hlgDecode(sig.y), hlgDecode(sig.z)) / E_DIFFUSE;
    float3 ol = openLogFwd3(L);
    float3 disp = sig;
    if (P.srcKind == 0) {
        if (P.displayMode == 0) disp = ol;
        else if (P.displayMode == 1) disp = rec709FromL(L);
        else if (P.displayMode == 2) disp = sig;
        else {
            float n = float(lut.get_width());
            float3 uvw = clamp(ol, 0.0f, 1.0f) * ((n - 1.0f) / n) + 0.5f / n;
            disp = clamp(lut.sample(lsm, uvw).xyz, 0.0f, 1.0f);
        }
    }
    // Monitoring measures the recorded signal (OpenLog encoded) or the source signal, never the display transform.
    float3 mon = (P.monitorEncoded == 1 && P.srcKind == 0) ? ol : sig;
    float ml = dot(mon, float3(0.2627f, 0.678f, 0.0593f));
    float3 o = disp;
    if (P.falseColorOn == 1) o = falseColor(ml);
    if (P.zebraOn == 1 && ml >= P.zebraLevel) {
        float stripe = fmod(float(gid.x + gid.y), 16.0f) < 8.0f ? 1.0f : 0.0f;
        o = mix(o, float3(stripe), 0.55f);
    }
    if (P.peakOn == 1) {
        float yl = inY.sample(sm, sp + float2(1, 0)).x - inY.sample(sm, sp - float2(1, 0)).x;
        float yd = inY.sample(sm, sp + float2(0, 1)).x - inY.sample(sm, sp - float2(0, 1)).x;
        if (sqrt(yl * yl + yd * yd) * 65535.0f / 64.0f / 876.0f > 0.06f) o = float3(0.1f, 1.0f, 0.4f);
    }
    outT.write(float4(o, 1.0f), gid);
}

// ---------------- Analysis kernel: luma histogram + waveform from the monitored signal ----------------
kernel void analysisKernel(texture2d<float, access::sample> inY [[texture(0)]],
                           texture2d<float, access::sample> inC [[texture(1)]],
                           device atomic_uint *hist [[buffer(0)]],      // 256 bins + 3*256 (R,G,B)
                           device atomic_uint *wave [[buffer(1)]],      // 256 columns x 128 rows
                           constant Params &P [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler sm(coord::pixel, filter::linear, address::clamp_to_edge);
    uint stride = 4;
    uint W = P.srcW, H = P.srcH;
    uint x = gid.x * stride, y = gid.y * stride;
    if (x >= W || y >= H) return;
    float yv = inY.read(uint2(x, y)).x;
    float2 cc = inC.sample(sm, float2(float(x) * 0.5f + 0.5f, (float(y) + 0.5f) * 0.5f)).xy;
    float3 sig;
    if (P.srcKind == 1) {
        float Y = (yv * 255.0f - 16.0f) / 219.0f; float cb = (cc.x * 255.0f - 128.0f) / 224.0f, cr = (cc.y * 255.0f - 128.0f) / 224.0f;
        sig = ycc2rgb709(Y, cb, cr);
    } else sig = sourceHLGSignal(yv, cc);
    sig = clamp(sig, 0.0f, 1.0f);
    float3 mon = sig;
    if (P.monitorEncoded == 1 && P.srcKind == 0) {
        float3 L = float3(hlgDecode(sig.x), hlgDecode(sig.y), hlgDecode(sig.z)) / E_DIFFUSE;
        mon = openLogFwd3(L);
    }
    float ml = clamp(dot(mon, float3(0.2627f, 0.678f, 0.0593f)), 0.0f, 1.0f);
    uint b = min(uint(ml * 255.0f + 0.5f), 255u);
    atomic_fetch_add_explicit(&hist[b], 1u, memory_order_relaxed);
    for (int c = 0; c < 3; c++) {
        uint bc = min(uint(clamp(mon[c], 0.0f, 1.0f) * 255.0f + 0.5f), 255u);
        atomic_fetch_add_explicit(&hist[256 + 256 * c + bc], 1u, memory_order_relaxed);
    }
    uint col = min(uint(float(x) / float(W) * 256.0f), 255u);
    uint row = min(uint(ml * 127.0f + 0.5f), 127u);
    atomic_fetch_add_explicit(&wave[row * 256 + col], 1u, memory_order_relaxed);
}
