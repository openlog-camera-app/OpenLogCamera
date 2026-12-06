import Foundation
import AVFoundation
import VideoToolbox

enum RecordingProfile: String, CaseIterable, Identifiable {
    case openLog = "OpenLog V1", nativeHLG = "Native HDR / HLG", sdr = "Standard SDR", appleLog = "Apple Log"
    var id: String { rawValue }
    var isTenBit: Bool { self != .sdr }
}

struct RecorderSettings {
    var url: URL; var width: Int; var height: Int; var fps: Int; var bitrate: Int
    var profile: RecordingProfile; var transform: CGAffineTransform
    var audioSettings: [String: Any]?
}

/// Owns AVAssetWriter. All mutation happens on `queue`. Failures are reported, never swallowed.
final class Recorder {
    private let queue = DispatchQueue(label: "openlog.recorder")
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted = false
    private var lastVideoPTS = CMTime.invalid
    private var startPTS = CMTime.invalid
    private(set) var settings: RecorderSettings?
    var onFailure: ((String) -> Void)?
    private(set) var framesWritten = 0
    private(set) var framesRejected = 0

    func start(_ s: RecorderSettings) throws {
        try queue.sync {
            let w = try AVAssetWriter(outputURL: s.url, fileType: .mov)
            w.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)   // file stays recoverable if the app dies
            let comp: [String: Any] = [
                AVVideoAverageBitRateKey: s.bitrate,
                AVVideoExpectedSourceFrameRateKey: s.fps,
                AVVideoMaxKeyFrameIntervalKey: s.fps,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: (s.profile.isTenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String,
            ]
            var vs: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: s.width, AVVideoHeightKey: s.height,
                                     AVVideoCompressionPropertiesKey: comp]
            switch s.profile {
            case .nativeHLG:
                vs[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                                                 AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                                                 AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
            case .sdr:
                vs[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                                 AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                                 AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
            case .openLog, .appleLog:
                break   // OpenLog V1: no standard transfer function code exists. Tags come from the pixel-buffer attachments
                        // (BT.2020 primaries + matrix only); transfer function is intentionally left unspecified.
            }
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vs)
            vi.expectsMediaDataInRealTime = true
            vi.transform = s.transform
            let fmt: OSType = s.profile.isTenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: fmt, kCVPixelBufferWidthKey as String: s.width,
                                        kCVPixelBufferHeightKey as String: s.height, kCVPixelBufferMetalCompatibilityKey as String: true,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: attrs)
            guard w.canAdd(vi) else { throw NSError(domain: "OpenLog", code: 1, userInfo: [NSLocalizedDescriptionKey: "Writer rejected video settings"]) }
            w.add(vi)
            if let a = s.audioSettings {
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: a); ai.expectsMediaDataInRealTime = true
                if w.canAdd(ai) { w.add(ai); audioInput = ai }
            }
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier(rawValue: "mdta/com.openlog.profile")
            item.dataType = "com.apple.metadata.datatype.UTF-8"
            item.value = (s.profile == .openLog ? "OpenLog V1 (custom log, BT.2020 primaries, scene-linear L with 1.0 = HLG reference white, signal = 64+876*s video range; transfer function intentionally unspecified)" : s.profile.rawValue) as NSString
            w.metadata = [item]
            guard w.startWriting() else { throw w.error ?? NSError(domain: "OpenLog", code: 2, userInfo: [NSLocalizedDescriptionKey: "startWriting failed"]) }
            writer = w; videoInput = vi; adaptor = ad; settings = s; sessionStarted = false; framesWritten = 0; framesRejected = 0; lastVideoPTS = .invalid
        }
    }

    /// Pixel buffer from the adaptor pool (IOSurface + Metal compatible), for GPU output.
    func makeBuffer() -> CVPixelBuffer? {
        queue.sync {
            guard let pool = adaptor?.pixelBufferPool else { return nil }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            return pb
        }
    }

    /// Returns false if the frame was rejected (backpressure / not recording / writer failed).
    @discardableResult
    func appendVideo(_ pb: CVPixelBuffer, pts: CMTime) -> Bool {
        queue.sync {
            guard let w = writer, let vi = videoInput, let ad = adaptor else { return false }
            if w.status == .failed { fail(w.error?.localizedDescription ?? "writer failed"); return false }
            guard w.status == .writing else { return false }
            if !sessionStarted { w.startSession(atSourceTime: pts); sessionStarted = true; startPTS = pts }
            if lastVideoPTS.isValid && CMTimeCompare(pts, lastVideoPTS) <= 0 { framesRejected += 1; return false }   // strictly ordered timestamps
            guard vi.isReadyForMoreMediaData else { framesRejected += 1; return false }
            if ad.append(pb, withPresentationTime: pts) { lastVideoPTS = pts; framesWritten += 1; return true }
            fail(w.error?.localizedDescription ?? "append failed"); return false
        }
    }

    func appendAudio(_ sb: CMSampleBuffer) {
        queue.async { [self] in
            guard sessionStarted, let ai = audioInput, let w = writer, w.status == .writing, ai.isReadyForMoreMediaData,
                  CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sb), startPTS) >= 0 else { return }
            ai.append(sb)
        }
    }

    private func fail(_ msg: String) { onFailure?(msg) }

    func stop(completion: @escaping (URL?, String?) -> Void) {
        queue.async { [self] in
            guard let w = writer else { completion(nil, "not recording"); return }
            let url = settings?.url
            videoInput?.markAsFinished(); audioInput?.markAsFinished()
            let hadSession = sessionStarted
            writer = nil; videoInput = nil; audioInput = nil; adaptor = nil
            if !hadSession { w.cancelWriting(); try? FileManager.default.removeItem(at: url!); completion(nil, "No frames were recorded"); return }
            w.finishWriting {
                if w.status == .completed { completion(url, nil) }
                else { completion(nil, "Finalization failed: " + (w.error?.localizedDescription ?? "unknown")) }
            }
        }
    }
    var isActive: Bool { queue.sync { writer != nil } }
}

enum Storage {
    static func freeBytes() -> Int64 {
        let u = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }
    static var recordingsDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
    }
    static func newFileURL(profile: RecordingProfile) -> URL {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let tag = profile.rawValue.replacingOccurrences(of: "[^A-Za-z0-9]", with: "", options: .regularExpression)
        return recordingsDir.appendingPathComponent("OL_\(f.string(from: Date()))_\(tag).mov")
    }
}
