import XCTest
@testable import OpenLogCamera
// NOTE: written on Linux, NOT RUN. They compile against OpenLogMath.swift and LUTStore.swift.

final class OpenLogMathTests: XCTestCase {
    struct Golden: Decodable { struct V: Decodable { let L: Double; let s: Double }; struct H: Decodable { let sig: Double; let E: Double }
        let vectors: [V]; let hlg: [H] }
    func golden() throws -> Golden {
        let url = Bundle(for: Self.self).url(forResource: "golden", withExtension: "json")!
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }
    func testMatchesPythonReference() throws {
        for v in try golden().vectors { XCTAssertEqual(OpenLogV1.forward(v.L), v.s, accuracy: 1e-9) }
        for h in try golden().hlg { XCTAssertEqual(OpenLogV1.hlgDecode(h.sig), h.E, accuracy: 1e-9) }
    }
    func testRoundTrip() {
        var l = 1e-5
        while l < OpenLogV1.lMax { XCTAssertEqual(OpenLogV1.inverse(OpenLogV1.forward(l)), l, accuracy: 1e-9); l *= 1.01 }
    }
    func testMonotonic() {
        var prev = -1.0
        for i in 0...100000 { let l = OpenLogV1.lMin + (OpenLogV1.lMax - OpenLogV1.lMin) * Double(i) / 100000
            let s = OpenLogV1.forward(l); XCTAssertGreaterThanOrEqual(s, prev); prev = s }
    }
    func testReferenceWhiteAndGray() {
        XCTAssertEqual(OpenLogV1.hlgDecode(0.75) / OpenLogV1.eDiffuse, 1.0, accuracy: 1e-12)
        XCTAssertEqual(OpenLogV1.forward(0.18), 0.44018666, accuracy: 1e-6)
        XCTAssertEqual(OpenLogV1.forward(1.0), 0.74457392, accuracy: 1e-6)
    }
    func testInvalidInput() {
        XCTAssertEqual(OpenLogV1.forward(.nan), OpenLogV1.y0, accuracy: 1e-12)
        XCTAssertEqual(OpenLogV1.forward(.infinity), OpenLogV1.y1, accuracy: 1e-12)
        XCTAssertTrue(OpenLogV1.inverse(.nan).isFinite)
    }
    func testQuantizationHalfCodeBound() {
        for c in 64...940 {
            let L = OpenLogV1.hlgDecode(OpenLogV1.signal(fromCode: c)) / OpenLogV1.eDiffuse
            let rt = OpenLogV1.inverse(OpenLogV1.signal(fromCode: OpenLogV1.code10(OpenLogV1.forward(L))))
            let slope = L >= 0 ? OpenLogV1.k / ((L + OpenLogV1.b) * log(2.0)) : OpenLogV1.slope0
            XCTAssertLessThanOrEqual(abs(rt - L), 0.5 / 876 / slope * 1.001)
        }
    }
}

final class LUTParserTests: XCTestCase {
    func cube(size: Int, rows: Int? = nil, extra: String = "") -> Data {
        var s = "LUT_3D_SIZE \(size)\n\(extra)"
        for _ in 0..<(rows ?? size * size * size) { s += "0.1 0.2 0.3\n" }
        return Data(s.utf8)
    }
    func testValid() throws { XCTAssertEqual(try LUTParser.parse(data: cube(size: 2), fallbackTitle: "t").size, 2) }
    func testWrongCount() { XCTAssertThrowsError(try LUTParser.parse(data: cube(size: 3, rows: 5), fallbackTitle: "t")) }
    func testBadSize() { XCTAssertThrowsError(try LUTParser.parse(data: cube(size: 1, rows: 1), fallbackTitle: "t")); XCTAssertThrowsError(try LUTParser.parse(data: cube(size: 100, rows: 0), fallbackTitle: "t")) }
    func testNaN() { XCTAssertThrowsError(try LUTParser.parse(data: Data("LUT_3D_SIZE 2\nnan 0 0\n".utf8), fallbackTitle: "t")) }
    func testBadDomain() { XCTAssertThrowsError(try LUTParser.parse(data: cube(size: 2, extra: "DOMAIN_MAX 2 2 2\n"), fallbackTitle: "t")) }
    func test1D() { XCTAssertThrowsError(try LUTParser.parse(data: Data("LUT_1D_SIZE 4\n0 0 0\n".utf8), fallbackTitle: "t")) }
    func testGarbage() { XCTAssertThrowsError(try LUTParser.parse(data: Data([0xff, 0xfe, 0x00]), fallbackTitle: "t")) }
}
