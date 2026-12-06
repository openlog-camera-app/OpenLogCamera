import Foundation
import Combine
import Metal

struct CubeLUT {
    let title: String
    let size: Int
    let rgba16f: [Float16]   // size^3 * 4, red fastest (matches .cube order and Metal 3D texture layout)
}

enum LUTError: LocalizedError {
    case tooLarge(Int), notText, missingSize, unsupported1D, badSize(Int), badDomain, badRow(Int), count(Int, Int), nonFinite
    var errorDescription: String? {
        switch self {
        case .tooLarge(let b): return "File too large (\(b) bytes). Limit is 64 MB."
        case .notText: return "File is not valid UTF-8 text."
        case .missingSize: return "LUT_3D_SIZE is missing."
        case .unsupported1D: return "1D LUTs are not supported."
        case .badSize(let n): return "Unsupported LUT_3D_SIZE \(n). Supported: 2 to 65."
        case .badDomain: return "Unsupported input domain. Only DOMAIN_MIN 0 0 0 / DOMAIN_MAX 1 1 1 is supported."
        case .badRow(let l): return "Malformed data row at line \(l)."
        case .count(let a, let b): return "Expected \(a) entries, found \(b)."
        case .nonFinite: return "LUT contains NaN or infinite values."
        }
    }
}

enum LUTParser {
    static let maxBytes = 64 * 1024 * 1024
    static func parse(data: Data, fallbackTitle: String) throws -> CubeLUT {
        if data.count > maxBytes { throw LUTError.tooLarge(data.count) }
        guard let text = String(data: data, encoding: .utf8) else { throw LUTError.notText }
        var size: Int?; var title = fallbackTitle
        var dmin = [Float](repeating: 0, count: 3), dmax = [Float](repeating: 1, count: 3)
        var values: [Float16] = []
        var lineNo = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            lineNo += 1
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            switch t[0] {
            case "TITLE": title = line.replacingOccurrences(of: "TITLE", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            case "LUT_1D_SIZE": throw LUTError.unsupported1D
            case "LUT_3D_SIZE":
                guard t.count == 2, let n = Int(t[1]) else { throw LUTError.badRow(lineNo) }
                guard (2...65).contains(n) else { throw LUTError.badSize(n) }
                size = n; values.reserveCapacity(n * n * n * 4)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                guard t.count == 4, let a = Float(t[1]), let b = Float(t[2]), let c = Float(t[3]) else { throw LUTError.badRow(lineNo) }
                if t[0] == "DOMAIN_MIN" { dmin = [a, b, c] } else { dmax = [a, b, c] }
            default:
                guard size != nil else { throw LUTError.missingSize }
                guard t.count == 3, let r = Float(t[0]), let g = Float(t[1]), let b = Float(t[2]) else { throw LUTError.badRow(lineNo) }
                guard r.isFinite, g.isFinite, b.isFinite else { throw LUTError.nonFinite }
                values.append(Float16(r)); values.append(Float16(g)); values.append(Float16(b)); values.append(1)
            }
        }
        guard let n = size else { throw LUTError.missingSize }
        guard dmin == [0, 0, 0], dmax == [1, 1, 1] else { throw LUTError.badDomain }
        guard values.count == n * n * n * 4 else { throw LUTError.count(n * n * n, values.count / 4) }
        return CubeLUT(title: title, size: n, rgba16f: values)
    }
    static func makeTexture(_ lut: CubeLUT, device: MTLDevice) -> MTLTexture? {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D; d.pixelFormat = .rgba16Float
        d.width = lut.size; d.height = lut.size; d.depth = lut.size; d.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: d) else { return nil }
        lut.rgba16f.withUnsafeBytes { p in
            tex.replace(region: MTLRegionMake3D(0, 0, 0, lut.size, lut.size, lut.size), mipmapLevel: 0, slice: 0,
                        withBytes: p.baseAddress!, bytesPerRow: lut.size * 8, bytesPerImage: lut.size * lut.size * 8)
        }
        return tex
    }
}

struct LUTEntry: Identifiable, Hashable {
    let id: String; let name: String; let isBuiltIn: Bool; let kind: String; let url: URL
}

final class LUTStore: ObservableObject {
    @Published var entries: [LUTEntry] = []
    @Published var lastImportMessage: String = ""
    static let userDir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ImportedLUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
    }()
    init() { reload() }
    func reload() {
        var out: [LUTEntry] = []
        let bundled = Bundle.main.urls(forResourcesWithExtension: "cube", subdirectory: "LUTs") ?? []
        for u in bundled.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let n = u.deletingPathExtension().lastPathComponent
            out.append(LUTEntry(id: "builtin:" + n, name: n, isBuiltIn: true, kind: n.contains("Creative") ? "Creative" : "Technical", url: u))
        }
        let user = (try? FileManager.default.contentsOfDirectory(at: Self.userDir, includingPropertiesForKeys: nil)) ?? []
        for u in user where u.pathExtension.lowercased() == "cube" {
            out.append(LUTEntry(id: "user:" + u.lastPathComponent, name: u.deletingPathExtension().lastPathComponent, isBuiltIn: false, kind: "Imported", url: u))
        }
        entries = out
    }
    /// Validate fully before copying into the app; invalid files are rejected and never stored.
    func importLUT(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            _ = try LUTParser.parse(data: data, fallbackTitle: url.lastPathComponent)
            let safe = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
            let dest = Self.userDir.appendingPathComponent(safe + ".cube")
            try data.write(to: dest, options: .atomic)
            lastImportMessage = "Imported \(safe).cube"
            reload()
        } catch {
            lastImportMessage = "Rejected: " + error.localizedDescription
        }
    }
    func delete(_ e: LUTEntry) { guard !e.isBuiltIn else { return }; try? FileManager.default.removeItem(at: e.url); reload() }
}
