import Foundation

/// CPU reference of OpenLog V1 (Double). Mirrors tools/openlog.py and Shaders.metal.
/// Input: scene-linear L, 1.0 = HLG reference white (HLG signal 0.75), domain [-0.005, Lmax].
/// Output: normalized signal 0...1, stored as 10-bit video range code = 64 + 876 * s.
enum OpenLogV1 {
    static let hlgA = 0.17883277, hlgB = 1 - 4 * 0.17883277
    static let hlgC = 0.5 - 0.17883277 * log(4 * 0.17883277)
    static var eDiffuse: Double { hlgDecode(0.75) }
    static var lMax: Double { 1 / eDiffuse }
    static let lMin = -0.005
    static let b = 0.02, y0 = 0.01, y1 = 0.99
    static var k: Double { (y1 - y0) / log2((lMax + b) / b) }
    static var slope0: Double { k / (b * log(2.0)) }

    static func hlgDecode(_ s: Double) -> Double {
        let s = min(max(s, 0), 1)
        return s <= 0.5 ? s * s / 3 : (exp((s - hlgC) / hlgA) + hlgB) / 12
    }
    static func hlgEncode(_ e: Double) -> Double {
        let e = max(e, 0)
        return e <= 1.0 / 12 ? (3 * e).squareRoot() : hlgA * log(max(12 * e - hlgB, 1e-30)) + hlgC
    }
    static func forward(_ lIn: Double) -> Double {
        let l = lIn.isNaN ? 0 : min(max(lIn, lMin), lMax)
        let s = l >= 0 ? y0 + k * log2((l + b) / b) : y0 + slope0 * l
        return min(max(s, 0), 1)
    }
    static func inverse(_ sIn: Double) -> Double {
        let s = sIn.isNaN ? y0 : min(max(sIn, 0), 1)
        return s >= y0 ? b * (exp2((s - y0) / k) - 1) : (s - y0) / slope0
    }
    static func code10(_ s: Double) -> Int { min(max(Int((64 + s * 876).rounded()), 4), 1019) }
    static func signal(fromCode c: Int) -> Double { (Double(c) - 64) / 876 }
}
