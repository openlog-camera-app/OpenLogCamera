import Foundation
import AVFoundation
import UIKit

enum Diagnostics {
    static func fourCC(_ v: FourCharCode) -> String {
        let b = [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]
        return String(bytes: b, encoding: .ascii) ?? "\(v)"
    }
    static func report(devices: [AVCaptureDevice], engine: CameraEngine) -> String {
        var lines: [String] = []
        lines.append("OpenLog Camera diagnostics")
        lines.append("Date: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("Device: \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)")
        lines.append("Thermal: \(ProcessInfo.processInfo.thermalState.rawValue)  Free storage: \(Storage.freeBytes() / 1_000_000) MB")
        for d in devices {
            lines.append("")
            lines.append("== \(d.localizedName) [\(d.deviceType.rawValue)] position=\(d.position.rawValue) ==")
            var seen = Set<String>()
            for f in d.formats {
                let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                guard dim.width >= 1920 else { continue }
                let sub = fourCC(CMFormatDescriptionGetMediaSubType(f.formatDescription))
                let fr = f.videoSupportedFrameRateRanges.map { "\(Int($0.minFrameRate))-\(Int($0.maxFrameRate))" }.joined(separator: ",")
                let cs = f.supportedColorSpaces.map { cs -> String in switch cs { case .sRGB: return "sRGB"; case .P3_D65: return "P3"; case .HLG_BT2020: return "HLG_BT2020"; case .appleLog: return "AppleLog"; default: return "cs\(cs.rawValue)" } }.joined(separator: "/")
                let line = "\(dim.width)x\(dim.height) \(sub) fps[\(fr)] cs[\(cs)] ISO[\(Int(f.minISO))-\(Int(f.maxISO))] binned=\(f.isVideoBinned) hdrVideo=\(f.isVideoHDRSupported) stab[std=\(f.isVideoStabilizationModeSupported(.standard)) cin=\(f.isVideoStabilizationModeSupported(.cinematic))]"
                if seen.insert(line).inserted { lines.append(line) }
            }
        }
        lines.append("")
        lines.append("Applied configuration: \(engine.applied)")
        lines.append(contentsOf: engine.configNotes.map { "NOTE: \($0)" })
        return lines.joined(separator: "\n")
    }
    static func export(_ text: String) -> URL? {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("OpenLog_Diagnostics.txt")
        try? text.write(to: u, atomically: true, encoding: .utf8); return u
    }
    /// Reads what the finished file actually contains (codec, bit depth, color tags) from its format description.
    static func inspect(url: URL) async -> String {
        let a = AVURLAsset(url: url)
        var out = [url.lastPathComponent]
        do {
            if let t = try await a.loadTracks(withMediaType: .video).first {
                let fd = (try await t.load(.formatDescriptions)).first
                let size = try await t.load(.naturalSize); let fps = try await t.load(.nominalFrameRate)
                let br = try await t.load(.estimatedDataRate)
                if let fd {
                    out.append("codec: \(fourCC(CMFormatDescriptionGetMediaSubType(fd)))  \(Int(size.width))x\(Int(size.height)) @ \(String(format: "%.2f", fps)) fps  ~\(Int(br / 1e6)) Mbps")
                    let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
                    out.append("bits/component: \(ext["BitsPerComponent"] ?? "n/a")  chroma: \(ext["ChromaSubsampling"] ?? "4:2:0")  fullRange: \(ext["FullRangeVideo"] ?? "no")")
                    out.append("primaries: \(ext["CVImageBufferColorPrimaries"] ?? "unspecified")  transfer: \(ext["CVImageBufferTransferFunction"] ?? "unspecified")  matrix: \(ext["CVImageBufferYCbCrMatrix"] ?? "unspecified")")
                }
            } else { out.append("no video track") }
            out.append("audio tracks: \(try await a.loadTracks(withMediaType: .audio).count)  duration: \(String(format: "%.2f", CMTimeGetSeconds(try await a.load(.duration)))) s")
        } catch { out.append("inspect failed: \(error.localizedDescription)") }
        return out.joined(separator: "\n")
    }
}
